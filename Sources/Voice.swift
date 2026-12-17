import Foundation
import AVFoundation
import Speech

// Startup and an explicit tap can overlap. They share the system prompt.
// Only the listener owns a capture engine, never the permission check.
@MainActor final class MicrophoneAccess {
    static let shared=MicrophoneAccess()
    private let status:() -> AVAuthorizationStatus
    private let request:() async -> Bool
    private var pending:Task<Bool,Never>?

    init(status:@escaping () -> AVAuthorizationStatus={AVCaptureDevice.authorizationStatus(for:.audio)},
         request:@escaping () async -> Bool={await AVCaptureDevice.requestAccess(for:.audio)}) {
        self.status=status
        self.request=request
    }
    func requestIfNeeded() async -> Bool {
        if let pending {return await pending.value}
        switch status() {
        case .authorized:return true
        case .notDetermined:
            guard !Task.isCancelled else {return false}
            let prompt=Task { [request] in await request() }
            pending=prompt
            defer {pending=nil}
            return await prompt.value
        default:return false
        }
    }
}

// One converter per input stream. Both the test file and microphone go through
// the same 40 ms PCM pipeline, including silence detection and finalization.
final class PCMStream: @unchecked Sendable {
    let converter: AVAudioConverter
    let output: AVAudioFormat
    let deliver: @Sendable (AVAudioPCMBuffer,Double,Double) -> Void
    let failed: @Sendable () -> Void
    init(_ input:AVAudioFormat, _ output:AVAudioFormat,
         deliver:@escaping @Sendable (AVAudioPCMBuffer,Double,Double)->Void,
         failed:@escaping @Sendable ()->Void) throws {
        guard let converter = AVAudioConverter(from:input,to:output) else { throw Issue("不支持当前麦克风格式。") }
        self.converter=converter; self.output=output; self.deliver=deliver; self.failed=failed
    }
    convenience init(_ input:AVAudioFormat, _ output:AVAudioFormat, _ stream:AsyncStream<AnalyzerInput>.Continuation,
                     _ update:@escaping @Sendable (Double,Double)->Void) throws {
        try self.init(input,output,deliver:{ out,level,time in
            stream.yield(AnalyzerInput(buffer:out))
            update(level,time)
        },failed:{stream.finish()})
    }
    func install(on node:AVAudioInputNode,format:AVAudioFormat) {
        node.installTap(onBus:0,bufferSize:AVAudioFrameCount(format.sampleRate*0.04),format:format) { [self] buffer,_ in
            feed(buffer)
        }
    }
    func feed(_ chunk: AVAudioPCMBuffer) {
        let n = Int(chunk.frameLength)
        guard n > 0 else { return }
        guard let a = chunk.floatChannelData?[0] else { failed();return }
        var energy: Float = 0
        for i in 0..<n { energy += a[i]*a[i] }
        let count = Double(n)*output.sampleRate/chunk.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat:output,frameCapacity:AVAudioFrameCount(ceil(count))+64) else { failed();return }
        var used = false
        var error: NSError?
        converter.convert(to:out,error:&error) { _, status in
            if used { status.pointee = .noDataNow; return nil }
            used=true; status.pointee = .haveData; return chunk
        }
        guard error == nil else {failed();return}
        guard out.frameLength>0 else {return}
        deliver(out,sqrt(Double(energy)/Double(n)),now())
    }
}

@MainActor final class Voice {
    private var endStream: AsyncStream<AnalyzerInput>.Continuation?
    private var engine: AVAudioEngine?
    private var player: Task<Void,Never>?
    private var analyzer: SpeechAnalyzer?
    private var lastSound = 0.0
    private var stopped = false
    private var cutoff = 0.0
    private var streamStart = 0.0
    private var endedBy = "manual"
    func finish() {
        if endStream != nil { cutoff=now() }
        if let engine {
            engine.stop(); engine.inputNode.removeTap(onBus:0); self.engine=nil
        }
        player?.cancel(); player=nil
        endStream?.finish(); endStream=nil
    }
    func cancel() {
        stopped = true; finish()
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
    }
    func recognize(sample: Bool, fileURL:URL?=nil, report: @escaping (String, Double) -> Void) async throws -> (String,Double) {
        defer { finish() }
        if !sample {
            guard await MicrophoneAccess.shared.requestIfNeeded() else { throw Issue("请在系统设置的隐私与安全性中允许麦克风。") }
            try Task.checkCancellation()
            guard !stopped else {throw CancellationError()}
        }
        let module = ContinuousVoice.transcriber()
        if await AssetInventory.status(forModules:[module]) != .installed {
            report("正在准备中文离线听写资源…",0)
            if let item = try await AssetInventory.assetInstallationRequest(supporting:[module]) {
                try await item.downloadAndInstall()
            }
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:[module])
        else { throw Issue("中文听写资源不可用，请在系统设置中启用普通话听写。") }
        let analyzer = SpeechAnalyzer(modules:[module])
        self.analyzer=analyzer
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        endStream=continuation
        try await analyzer.prepareToAnalyze(in:format)
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        let start = now()
        streamStart=start
        let meter: @Sendable (Double,Double) -> Void = { [weak self] level,time in
            Task { @MainActor in
                guard let self, self.endStream != nil else { return }
                if level > 0.009 { self.lastSound=time }
                report("",min(1,level*9))
                if self.lastSound > 0 && time-self.lastSound >= 560 {
                    self.endedBy="silence"; self.finish()
                } else if time-start > 12000 {self.endedBy="limit"; self.finish()}
            }
        }
        if sample {
            guard let url = fileURL else { throw Issue("缺少测试音频。") }
            let file = try AVAudioFile(forReading:url)
            let f = file.processingFormat
            let pipe = try PCMStream(f,format,continuation,meter)
            let frames = AVAudioFrameCount(f.sampleRate * 0.04)
            player = Task {
                do {
                    var count = 0
                    while !Task.isCancelled, let buffer = AVAudioPCMBuffer(pcmFormat:f,frameCapacity:frames) {
                        if file.framePosition < file.length {
                            try file.read(into:buffer,frameCount:min(frames,AVAudioFrameCount(file.length-file.framePosition)))
                        } else {
                            buffer.frameLength=frames
                            buffer.floatChannelData?[0].update(repeating:0,count:Int(frames))
                        }
                        count += Int(buffer.frameLength)
                        let delay = start + Double(count)*1000/f.sampleRate - now()
                        if delay > 0 { try await Task.sleep(for:.milliseconds(delay)) }
                        try Task.checkCancellation()
                        pipe.feed(buffer)
                        if count > Int(file.length)+Int(f.sampleRate) { break }
                    }
                } catch {if !Task.isCancelled { endedBy="error"; finish() }; return}
                if !Task.isCancelled { endedBy="file"; finish() }
            }
        } else {
            let engine=AVAudioEngine(), node=engine.inputNode
            let f=node.outputFormat(forBus:0)
            guard f.sampleRate>0, f.channelCount>0 else { throw Issue("未找到可用麦克风。") }
            let pipe = try PCMStream(f,format,continuation,meter)
            pipe.install(on:node,format:f)
            self.engine=engine
            try engine.start()
        }
        report(sample ? "正在转写测试音频…" : "请说话，停顿后自动执行",0)
        let watchdog = Task {
            try await Task.sleep(for:.seconds(17))
            self.endedBy="limit"; self.finish()
            await analyzer.cancelAndFinishNow()
        }
        defer { watchdog.cancel() }
        let reader = Task { () throws -> String in
            var fixed="", partial=""
            for try await result in module.results {
                let part = String(result.text.characters)
                if result.isFinal { fixed += part; partial="" } else { partial=part }
                if !stopped { report(fixed+partial, -1) }
            }
            return (fixed+partial).trimmingCharacters(in:.whitespacesAndNewlines)
        }
        defer { reader.cancel() }
        if let end = try await analyzer.analyzeSequence(stream) {
            try await analyzer.finalizeAndFinish(through:end)
        } else { await analyzer.cancelAndFinishNow() }
        let words = try await reader.value
        if cutoff==0 { endedBy="analyzer"; finish() }
        guard endedBy != "error" else { throw Issue("读取测试音频失败。") }
        guard endedBy != "limit" else {throw Issue("听写超过 12 秒，未执行。请在安静环境重试。")}
        guard endedBy != "analyzer" else {throw Issue("音频流意外中断，未执行。")}
        try Task.checkCancellation()
        guard !words.isEmpty, lastSound>0 else { throw Issue("没有听清，请靠近麦克风重试。") }
        return (words,lastSound)
    }
}
