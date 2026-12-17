import AppKit
import AVFoundation
import Speech

enum VoiceEvent {
    case ready, level(Double), began(Double), partial(String), phrase(String,Double), notice(String)
}

// Apply only to completed dictation in the UI. The recognizer's own string
// remains the source for control commands, model input and verbatim text.
enum VoicePunctuation {
    private static let literals=CharacterSet(charactersIn:"./\\:@_\u{60}「」『』“”‘’\"'").union(.newlines)
    static func display(_ raw:String) -> String {
        guard let end=raw.last,end.isLetter,
              raw.range(of:#"\p{Han}"#,options:.regularExpression) != nil,
              raw.rangeOfCharacter(from:literals)==nil,
              !["输入","键入","写入","粘贴","原样","照抄"].contains(where:raw.contains)
        else {return raw}
        let question=raw.range(of:#"^(?:为什么|怎么|能否|能不能|可不可以)|(?:吗|呢|什么|(?:几点|多少)了?|哪里|哪儿|怎么样|怎么办)$"#,
                               options:.regularExpression) != nil
        guard question || raw.count>=4 else {return raw}
        let clauses=raw.replacingOccurrences(of:#"([\p{Han}A-Za-z0-9])(然后|再帮我)(?=\p{Han}{2})"#,
                                              with:"$1，$2",options:.regularExpression)
        return clauses+(question ? "？":"。")
    }
}

@MainActor protocol VoiceListener:AnyObject {
    func listen(_ emit:@escaping @MainActor (VoiceEvent)->Void) async throws
    func cancel()
}

// Track sound in audio time. A blocked UI must never manufacture a pause.
struct VoiceBoundary {
    enum Action:Equatable {case idle, begin, append, finish, discard, suppress}
    private var voiced=0.0
    private var quiet=0.0
    private var duration=0.0
    private var ignoring=false
    private var preview=""
    private var unchangedMS=0.0
    private var canShorten=false
    static let soundThreshold=0.009
    // Keep recovery and long-utterance suppression independent of fast endpoints.
    static let pauseMS=800.0
    static let limitMS=30_000.0

    // Only a hint for the silence timer. Never dispatch a recognizer preview.
    mutating func updatePreview(_ text:String) {
        guard duration>0,!ignoring,text != preview else {return}
        preview=text
        unchangedMS=0
        let words=text.trimmingCharacters(in:.whitespacesAndNewlines)
        canShorten=words.filter({$0.isLetter || $0.isNumber}).count>=3 &&
            !["，",",","、","：",":","…","然后","还有","以及","或者","但是","如果","帮我","改成"].contains(where:words.hasSuffix)
    }

    mutating func feed(rms:Double, ms:Double) -> Action {
        let sound = rms>Self.soundThreshold
        quiet = sound ? 0 : quiet+ms
        if ignoring {
            if quiet>=Self.pauseMS { self=VoiceBoundary() }
            return .suppress
        }
        if duration==0 {
            voiced = sound ? voiced+ms : 0
            guard voiced>=65 else { return .idle }
            duration=voiced
            return .begin
        }
        duration+=ms
        unchangedMS+=ms
        let shortPause = duration-quiet>3_000 ? 600.0:440.0
        if quiet>=Self.pauseMS || (canShorten && unchangedMS>=120 && quiet>=shortPause) {
            self=VoiceBoundary()
            return .finish
        }
        if duration-quiet>Self.limitMS {
            ignoring=true
            return .discard
        }
        return .append
    }
}

// Silent packets are healthy input. Only missing packets trigger a wait.
// A new phrase may start after a full pause, never mid-sentence on reconnection.
struct VoiceContinuity {
    enum Action:Equatable {case accept, ignore, wait, recovering, ready}
    private enum State {case active, waiting, recovering}
    private var state=State.active
    private var lastFrame:Double
    private var quiet=0.0
    init(start:Double) {lastFrame=start}
    mutating func tick(at time:Double)->Action {
        guard state != .waiting,time-lastFrame>=2_000 else {return .ignore}
        state = .waiting
        return .wait
    }
    mutating func frame(at time:Double,rms:Double,ms:Double)->Action {
        // Detect a gap even if the main actor could not enqueue a timer tick.
        _=tick(at:time)
        lastFrame=max(lastFrame,time)
        if state == .active {return .accept}
        let first=state == .waiting
        if first {state = .recovering;quiet=0}
        quiet = rms>VoiceBoundary.soundThreshold ? 0 : quiet+ms
        if quiet>=VoiceBoundary.pauseMS {
            state = .active
            return .ready
        }
        return first ? .recovering : .ignore
    }
}

// Each sentence owns its recognizer and result stream. Audio for the next one
// keeps arriving in the shared capture stream while this decoder finalizes.
@MainActor private final class SentenceDecoder {
    let id=UUID()
    private let analyzer:SpeechAnalyzer
    private let input:AsyncStream<AnalyzerInput>.Continuation
    private let result:Task<String,Error>
    private var timeout:Task<Void,Never>?
    init(format:AVAudioFormat, partial:@escaping @MainActor (UUID,String)->Void) {
        let module=ContinuousVoice.transcriber()
        let analyzer=SpeechAnalyzer(modules:[module])
        self.analyzer=analyzer
        let (audio,input)=AsyncStream<AnalyzerInput>.makeStream()
        self.input=input
        result=Task { [id] in
            try Task.checkCancellation()
            try await analyzer.prepareToAnalyze(in:format)
            try Task.checkCancellation()
            let reader=Task { () throws -> String in
                var final=""
                for try await item in module.results {
                    try Task.checkCancellation()
                    let part=String(item.text.characters)
                    if item.isFinal {final+=part}
                    partial(id,item.isFinal ? final : final+part)
                }
                return final.trimmingCharacters(in:.whitespacesAndNewlines)
            }
            defer {reader.cancel()}
            if let end=try await analyzer.analyzeSequence(audio) {
                try await analyzer.finalizeAndFinish(through:end)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            let text=try await reader.value
            try Task.checkCancellation()
            return text
        }
    }
    func append(_ buffer:AVAudioPCMBuffer) {
        input.yield(AnalyzerInput(buffer:buffer))
    }
    func finish() async throws -> String {
        input.finish()
        timeout=Task { [weak self] in
            do { try await Task.sleep(for:.seconds(6)) } catch { return }
            self?.cancel()
        }
        defer { timeout?.cancel() }
        return try await result.value
    }
    func cancel() {
        timeout?.cancel()
        result.cancel()
        input.finish()
        Task { [analyzer] in await analyzer.cancelAndFinishNow() }
    }
}

@MainActor final class ContinuousVoice:VoiceListener {
    // Every delivered PCM buffer is a fresh converter output, never the tap's
    // reusable buffer. Ownership transfers to the single consumer on yield.
    private struct Frame:@unchecked Sendable {
        let buffer:AVAudioPCMBuffer
        let rms:Double
        let time:Double
        var ms:Double {Double(buffer.frameLength)*1000/buffer.format.sampleRate}
    }
    private enum Packet:Sendable {case audio(Frame), tick(Double)}
    private typealias Source=AsyncThrowingStream<Packet,Error>
    private var engine:AVAudioEngine?
    private var frames:Source.Continuation?
    private var decoder:SentenceDecoder?
    private var player:Task<Void,Never>?
    private var watchdog:Task<Void,Never>?
    private var cancelled=false
    private var stopReason:Issue?
    private var observers=[(NotificationCenter,NSObjectProtocol)]()
    private let sample:URL?
    init(sample:URL?=nil) {self.sample=sample}

    // The short dictation preset finalizes individual fragments frequently.
    // Keep the live preview but let the analyzer punctuate the full utterance
    // when VoiceBoundary ends it, using the same local assets.
    static let dictationPreset=DictationTranscriber.Preset(contentHints:[],transcriptionOptions:[.punctuation],
                                                           reportingOptions:[.volatileResults],attributeOptions:[])
    static func transcriber() -> DictationTranscriber {
        DictationTranscriber(locale:Locale(identifier:"zh_CN"),preset:dictationPreset)
    }
    private func monitorSession() {
        func observe(_ center:NotificationCenter,_ name:Notification.Name) {
            let token=center.addObserver(forName:name,object:nil,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated {self?.cancel()}
            }
            observers.append((center,token))
        }
        let workspace=NSWorkspace.shared.notificationCenter
        observe(workspace,NSWorkspace.willSleepNotification)
        observe(workspace,NSWorkspace.screensDidSleepNotification)
        observe(workspace,NSWorkspace.sessionDidResignActiveNotification)
        observe(DistributedNotificationCenter.default(),Notification.Name("com.apple.screenIsLocked"))
    }
    func cancel() {
        cancelled=true
        for (center,token) in observers {center.removeObserver(token)}
        observers.removeAll()
        watchdog?.cancel(); watchdog=nil
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus:0)
            self.engine=nil
        }
        player?.cancel(); player=nil
        frames?.finish();frames=nil
        decoder?.cancel();decoder=nil
    }
    private func check() throws {
        try Task.checkCancellation()
        if let stopReason {throw stopReason}
        if cancelled {throw CancellationError()}
    }
    private func checkMicrophone() throws {
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
            throw Issue("请在系统设置中允许麦克风后手动开启听写。")
        }
        if let engine,!engine.isRunning {
            throw Issue("音频设备已停止，请检查设备后手动开启听写。")
        }
    }
    func listen(_ emit:@escaping @MainActor (VoiceEvent)->Void) async throws {
        defer {cancel()}
        try check()
        if sample==nil {
            monitorSession()
            _=await MicrophoneAccess.shared.requestIfNeeded()
            try checkMicrophone()
        }
        try check()
        let module=Self.transcriber()
        if await AssetInventory.status(forModules:[module]) != .installed {
            emit(.notice("正在准备中文离线听写资源…"))
            if let job=try await AssetInventory.assetInstallationRequest(supporting:[module]) {
                try check()
                try await job.downloadAndInstall()
            }
        }
        guard let format=await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:[module]) else {
            throw Issue("请在系统设置中启用普通话听写。")
        }
        try check()
        let (source,continuation)=Source.makeStream(bufferingPolicy:.bufferingOldest(180))
        frames=continuation
        let file=try sample.map {try AVAudioFile(forReading:$0)}
        if file==nil {try checkMicrophone()}
        let audio=file==nil ? AVAudioEngine() : nil
        guard let f=file?.processingFormat ?? audio?.inputNode.outputFormat(forBus:0),
              f.sampleRate>0,f.channelCount>0 else {throw Issue("未找到可用麦克风。")}
        let pipe=try PCMStream(f,format,deliver:{ buffer,rms,time in
            let outcome=continuation.yield(.audio(Frame(buffer:buffer,rms:rms,time:time)))
            if case .dropped=outcome {
                continuation.finish(throwing:Issue("听写处理跟不上音频，已关闭麦克风，请重新开启。"))
            }
        },failed:{continuation.finish(throwing:Issue("音频转换中断，已关闭麦克风。"))})
        if let file {
            player=play(file,pipe,continuation)
        } else if let audio {
            pipe.install(on:audio.inputNode,format:f)
            engine=audio
            try audio.start()
            watchdog=Task { [weak self] in
                while !Task.isCancelled {
                    do {try await Task.sleep(for:.seconds(1))} catch {return}
                    guard let self,!self.cancelled else {return}
                    do {try self.checkMicrophone()} catch {
                        self.stopReason=Issue(error.localizedDescription)
                        self.cancel()
                        return
                    }
                    // Queue ticks beside captured audio. Slow decoding must
                    // not turn a backlog of valid packets into a false gap.
                    continuation.yield(.tick(now()))
                }
            }
        }
        var continuity=VoiceContinuity(start:now())
        emit(.ready)
        var boundary=VoiceBoundary()
        var lead=[Frame](),leadMS=0.0,lastSound=0.0
        for try await packet in source {
            try check()
            if file==nil {
                let action:VoiceContinuity.Action
                switch packet {
                case .tick(let time):action=continuity.tick(at:time)
                case .audio(let frame):action=continuity.frame(at:frame.time,rms:frame.rms,ms:frame.ms)
                }
                switch action {
                case .accept:break
                case .ignore:continue
                case .wait,.recovering,.ready:
                    decoder?.cancel();decoder=nil
                    boundary=VoiceBoundary()
                    lead.removeAll();leadMS=0;lastSound=0
                    emit(.level(0))
                    if action == .wait {
                        emit(.notice("麦克风输入中断，正在等待设备恢复。未完成的语句已丢弃。"))
                    } else if action == .recovering {
                        emit(.notice("音频已恢复，请停顿一秒后重新说。"))
                    } else {
                        try checkMicrophone()
                        emit(.ready)
                    }
                    continue
                }
            }
            guard case .audio(let frame)=packet else {continue}
            emit(.level(min(1,frame.rms*9)))
            if frame.rms>VoiceBoundary.soundThreshold {lastSound=frame.time}
            switch boundary.feed(rms:frame.rms,ms:frame.ms) {
            case .idle:
                lead.append(frame)
                leadMS+=frame.ms
                while leadMS>360, !lead.isEmpty {leadMS-=lead.removeFirst().ms}
            case .begin:
                // Use capture time, not recognition or delivery time. Include
                // the complete pre-roll to reject audio preceding a review.
                let first=lead.first ?? frame
                emit(.began(first.time-first.ms))
                let turn=SentenceDecoder(format:format) { [weak self] id,words in
                    guard self?.decoder?.id==id else {return}
                    boundary.updatePreview(words)
                    emit(.partial(words))
                }
                decoder=turn
                for item in lead {turn.append(item.buffer)}
                lead.removeAll(keepingCapacity:true);leadMS=0
                turn.append(frame.buffer)
            case .append:
                decoder?.append(frame.buffer)
            case .finish:
                guard let turn=decoder else {continue}
                turn.append(frame.buffer)
                let text:String
                do {
                    text=try await turn.finish()
                } catch {
                    try check()
                    turn.cancel()
                    decoder=nil
                    emit(.notice("本句转写失败，未执行。可以继续说。"))
                    continue
                }
                decoder=nil
                try check()
                if file==nil {try checkMicrophone()}
                if text.isEmpty {emit(.notice("没有听清，请再说一遍。"))}
                else {emit(.phrase(text,lastSound))}
            case .discard:
                decoder?.cancel();decoder=nil
                emit(.notice("单句超过 30 秒，已丢弃。请停顿后重新说。"))
            case .suppress: break
            }
        }
        try check()
        if sample==nil {throw Issue("收音已中断，请重新开启。")}
    }

    // Offline verification uses a single file with pauses and the same live
    // segmentation, conversion and dictation path. No sound is played aloud.
    private func play(_ file:AVAudioFile,_ pipe:PCMStream,_ stream:Source.Continuation) -> Task<Void,Never> {
        Task {
            let format=file.processingFormat
            let n=AVAudioFrameCount(format.sampleRate*0.04)
            let start=now()
            var count=0
            do {
                while count<Int(file.length)+Int(format.sampleRate*1.1) {
                    try Task.checkCancellation()
                    guard let block=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:n) else {throw Issue("音频缓冲区不可用。")}
                    if file.framePosition<file.length {
                        try file.read(into:block,frameCount:min(n,AVAudioFrameCount(file.length-file.framePosition)))
                    } else {
                        block.frameLength=n
                        for ch in 0..<Int(format.channelCount) {
                            block.floatChannelData?[ch].update(repeating:0,count:Int(n))
                        }
                    }
                    count+=Int(block.frameLength)
                    let delay=start+Double(count)*1000/format.sampleRate-now()
                    if delay>0 {try await Task.sleep(for:.milliseconds(delay))}
                    try Task.checkCancellation()
                    pipe.feed(block)
                }
                stream.finish()
            } catch {stream.finish(throwing:error)}
        }
    }
}
