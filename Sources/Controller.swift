import SwiftUI
import ScreenCaptureKit

struct VoiceTurn:Identifiable {
    let id=UUID()
    let phrase:QueuedPhrase
    var instruction:String {phrase.text}
    let updates:[QueuedPhrase]
    var displayInstruction:String {([phrase.displayText]+updates.map(\.displayText)).joined(separator:"\n")}
    var contextInstruction:String {([instruction]+updates.map(\.text)).joined(separator:"\n")}
    let summary:String
    let answers:[AgentAnswer]
}

struct QueuedPhrase:Identifiable {
    let id=UUID()
    let text:String
    let displayText:String
    let tail:Double
    let input:Input

    init(text:String,tail:Double,input:Input = .mic) {
        self.text=text
        self.tail=tail
        self.input=input
        // Never feed presentation-only punctuation to the model or tools.
        displayText=input == .mic ? VoicePunctuation.display(text) : text
    }
}

@MainActor final class Controller: ObservableObject {
    let board=Board(frame:NSRect(x:0,y:0,width:540,height:316))
    @Published var key=""
    @Published var savedCredential=false
    @Published var credentialNotice=""
    @Published var route:Route = .deep
    @Published private(set) var agentMode=false
    @Published private(set) var agentEvents=[String]()
    // Result text stays in memory, separate from progress events and exportable timing.
    @Published private(set) var agentAnswers=[AgentAnswer]()
    @Published private(set) var launchTicks=0
    private let unified:Bool
    var assistantDecide:AssistantAgent.Decide = { context,key in
        try await AssistantAPI.withPreferences(context,key:key,preferences:{
            LongTermMemory.shared.modelNotes(key:key)
        })
    }
    @Published var draft=""
    @Published var permissionNeeded=false
    @Published private(set) var waitReason=""
    @Published private(set) var autoResume=false
    @Published private(set) var needsReply=false
    var takeoverQuietMS=1800.0
    private var waitingSince:Double?
    private var resumeRequested=false
    private var session:AssistantSession?
    private var finishingTool:Task<Void,Never>?
    private var speechInSettings=false
    private var utteranceOwner:UUID?
    private var ignoreAudioThrough:Double?
    @Published private var amendments=[QueuedPhrase]()
    var interventions:[String] {amendments.map(\.text)}
    var displayedInterventions:[String] {amendments.map(\.displayText)}
    private var waitingForUser:CheckedContinuation<Void,Never>?
    private var monitoringInput=false
    private var currentReview=0.0
    private var appObserver:NSObjectProtocol?
    private var lastExternal:NSRunningApplication?
    @Published var command=""
    private var activePhrase:QueuedPhrase?
    var displayCommand:String {
        guard let activePhrase,activePhrase.text==command else {return command}
        return activePhrase.displayText
    }
    @Published var status="点击麦克风，说「请点击音乐」"
    @Published var error=false
    @Published var level=0.0
    @Published var busy=false
    @Published var stopKeyActive=false
    private let stopKey=StopKey()
    private func releaseKey() {stopKey.remove();stopKeyActive=false}
    private var speculative: Task<BoardRead,Error>?
    private var previewRead:Task<BoardRead,Error>?
    private func dropPreviewRead() {previewRead?.cancel();previewRead=nil}
    @Published private(set) var listening=false
    @Published private(set) var continuous=false
    @Published private(set) var heard=""
    @Published private(set) var queuedPhrases=[QueuedPhrase]()
    var queuedCount:Int {queuedPhrases.count}
    @Published var voiceConfirmationEnabled=false {
        didSet {
            guard oldValue != voiceConfirmationEnabled else {return}
            if !approval.isEmpty {voiceHint=""}
            updateVoiceApproval()
        }
    }
    @Published private(set) var confirmationCode=""
    private var approvalExpiry:Task<Void,Never>?
    private var reviewStarted:Double?
    private var codeStarted:Double?
    private var utteranceStarted:Double?
    private var codeDeck=[Int]()
    private var lastCode:Int?
    private static let validForMS=45_000.0
    @Published private(set) var voiceHint=""
    @Published private(set) var voiceHistory=[VoiceTurn]()
    private var micID=UUID()
    private var listener:VoiceListener?
    private var listeningTask:Task<Void,Never>?
    private let makeListener:@MainActor ()->VoiceListener
    private var skipRequested=false
    private var phraseExecuting=false
    @Published var settings=false {
        didSet {
            if settings && compact {compact=false}
            if unified && settings && utteranceStarted != nil {speechInSettings=true}
        }
    }
    @Published private(set) var compact=false
    // Bound only by the live workspace. No panel is created by headless tests.
    var presentResult:((String,Data?) -> Void)?
    @Published var history=[Timing]()
    @Published var windows=[SCWindow]()
    @Published var target:SCWindow?
    let feed=WindowFeed()
    let index=WindowIndex()
    private let wake=StopKey(wake:true)
    private let takeover:Takeover
    private let accessCheck:()->Bool
    @Published var wakeReady=false
    @Published private(set) var approval=""
    @Published var paused=[Operation]()
    @Published var progress=""
    private var strictApproval=false
    private var remaining=[Operation]()
    private var engine:Executor?
    func enableWake() {
        wakeReady=wake.register { [weak self] in
            guard let self,let window=NSApp.windows.first(where:{$0.canBecomeMain && !($0 is NSPanel) && !$0.isSheet}),
                  window.attachedSheet==nil else {return}
            if window.isMiniaturized || NSApp.isHidden {
                NSApp.unhide(nil)
                if window.isMiniaturized {window.deminiaturize(nil)}
                window.orderFront(nil)
                return
            }
            self.toggleHUD()
        }
    }
    func toggleHUD() {
        guard !settings else {return}
        compact.toggle()
    }
    func setAgentMode(_ enabled:Bool) {
        guard !unified,!busy,!continuous,agentMode != enabled else {return}
        choose(nil)
        voiceConfirmationEnabled=false
        agentMode=enabled
        voiceHistory=[];voiceHint=""
        agentEvents=[]
        agentAnswers=[]
        command=""
        if enabled { status="输入任务或点麦克风，核对后再开始。" }
    }
    func bindForeground() {
        guard !busy,!continuous,!agentMode,let app=NSWorkspace.shared.frontmostApplication,app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            status="先将目标窗口置于前台，再从悬浮栏选择。";return
        }
        launch {
            let pid=app.processIdentifier
            let windows=try await Desktop.windows().filter{$0.owningApplication?.processID==pid}
            try Task.checkCancellation()
            let element=AXUIElementCreateApplication(pid)
            guard let active=Desktop.attr(element,kAXFocusedWindowAttribute),
                  let selected=windows.first(where: {w in
                      guard let root=try? Desktop.root(w) else {return false}
                      return CFEqual(root,active)
                  }), NSWorkspace.shared.frontmostApplication?.processIdentifier==pid
            else {throw Issue("无法确定前台窗口，请在主面板手动选择。")}
            self.choose(selected)
        }
    }
    func resume() {
        guard !paused.isEmpty,!busy,!continuous,let w=target,!videoDemo else {return}
        let actions=paused;paused=[]
        launch {
            let t=try await self.external(w,actions,now(),Timing(route:self.route,input:.text,external:true))
            self.history.insert(t,at:0);self.status=t.outcome
        }
    }
    func giveControl() {
        guard busy else {return}
        let rest=Array(remaining.dropFirst(engine?.dispatched == true ? 1 : 0))
        if unified {
            // The agent consumes the latched input at the next dispatch boundary.
            // Preserve the conversation and the microphone.
            guard waitReason.isEmpty else {return}
            waitingSince=now()
            autoResume=true
            waitReason="你正在操作电脑，我会等键鼠空闲后重新查看界面。"
            status=waitReason
            return
        }
        if continuous {
            queuedPhrases.removeAll()
            cancelAction()
            status="已让出控制，清空了排队任务。麦克风仍在听。"
            return
        }
        stop()
        paused=rest
        status=rest.isEmpty ? "已让出控制，请核对最后一步。" : "已暂停 · 继续前会重新定位"
    }
    private let videoBoard=Board(frame:NSRect(x:0,y:0,width:552,height:320))
    private var sourceWindow:NSWindow?
    var videoDemo:Bool { sourceWindow != nil && target != nil }
    var boardMode:Bool { !agentMode && (target==nil || videoDemo) }
    private var activeBoard:Board {videoDemo ? videoBoard : board}
    @Published var fast=true
    @Published var pending:Decision?
    @Published var showingWindows=false
    @Published var selected=""
    private var task: Task<Void,Never>?
    private var voice:Voice?
    private var confirmation:CheckedContinuation<Bool,Never>?
    private var token=UUID()
    var apiKey:String { key.trimmingCharacters(in:.whitespacesAndNewlines) }
    init(unified:Bool=false,takeover:Takeover=Takeover(),accessCheck:@escaping ()->Bool={AXIsProcessTrusted()},
         makeListener:@escaping @MainActor ()->VoiceListener={ContinuousVoice()}) {
        self.unified=unified
        self.makeListener=makeListener
        self.accessCheck=accessCheck
        self.takeover=takeover
        if unified {
            agentMode=true
            status="输入任务，或打开麦克风。"
            let workspace=NSWorkspace.shared
            if let app=workspace.frontmostApplication,app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                lastExternal=app
            }
            appObserver=workspace.notificationCenter.addObserver(forName:NSWorkspace.didActivateApplicationNotification,
                                                                  object:nil,queue:.main) { [weak self] note in
                guard let app=note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.activationPolicy == .regular,app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {return}
                MainActor.assumeIsolated { self?.lastExternal=app }
            }
        }
        feed.changed={ [weak self] in
            guard let self,self.strictApproval,self.pending != nil else {return}
            self.resolve(false)
        }
        board.onPick={ [weak self] title in self?.selected=title }
    }
    func showVideoBoard() {
        guard !continuous else {return}
        choose(nil)
        launch {
            let window=NSWindow(contentRect:self.videoBoard.bounds,styleMask:[.titled],backing:.buffered,defer:false)
            window.title="SeekDive · 视频源  ·  拖动此窗口可与预览并排"
            window.isReleasedWhenClosed=false
            window.contentView=self.videoBoard
            if let main=NSApp.mainWindow,let screen=main.screen {
                let x=min(screen.visibleFrame.maxX-window.frame.width,main.frame.maxX+8)
                window.setFrameTopLeftPoint(NSPoint(x:x,y:main.frame.maxY))
            } else { window.center() }
            window.orderFrontRegardless()
            NSApp.mainWindow?.orderFront(nil)
            var attached=false
            defer { if !attached { window.orderOut(nil) } }
            try await Task.sleep(for:.milliseconds(250))
            let content=try await SCShareableContent.currentProcess
            try Task.checkCancellation()
            guard let w=content.windows.first(where:{$0.windowID==CGWindowID(window.windowNumber)}) else {
                throw Issue("无法读取测试窗口。")
            }
            self.sourceWindow=window; attached=true
            self.target=w; self.feed.start(w)
            self.status="视频练习窗口 · 试试「点击天气」"
        }
    }
    func choose(_ w:SCWindow?) {
        guard !continuous else {return}
        sourceWindow?.orderOut(nil);sourceWindow=nil
        feed.stop();index.stop();paused=[]
        target=w; showingWindows=false
        if let w {feed.start(w);index.attach(w)}
        status=w==nil ? "试试「先点天气，再点音乐」" : "本地实时预览 · 先核对每一步，再确认执行"
        error=false
    }
    func listWindows() {
        guard !continuous else {return}
        launch {
            self.status="正在读取可见窗口…"
            self.windows=try await Desktop.windows()
            try Task.checkCancellation()
            self.showingWindows=true; self.status="请选择一个目标窗口"
        }
    }
    func shuffle() { activeBoard.shuffle(); selected="" }
    func shutdown() {
        stop()
        choose(nil)
        if let observer=appObserver {NSWorkspace.shared.notificationCenter.removeObserver(observer);appObserver=nil}
        wake.remove();presentResult=nil;compact=false;draft=""
        // The offline benchmark inspects numeric samples after shutdown.
        if unified {history.removeAll()}
        else {for i in history.indices {history[i].outcome=""}}
        agentAnswers=[];agentEvents=[];voiceHistory=[];activePhrase=nil;amendments=[];command=""
    }
    func repeatVoice() {stop();toggleListening()}
    private func bindStopKey() {
        guard !stopKeyActive else {return}
        stopKeyActive=stopKey.register { [weak self] in self?.stop() }
    }

    // The microphone and the current action have separate lifetimes and tokens.
    func toggleListening() {
        if continuous {
            closeListener()
            if !busy {status="麦克风已关闭";error=false}
            return
        }
        guard (unified || !busy),!settings,!showingWindows else {return}
        if agentMode && !unified && !accessCheck() {
            status="请先授权辅助功能 · 尚未开始收音";settings=true;return
        }
        if (agentMode || (boardMode && route == .deep)) && apiKey.isEmpty {
            settings=true;return
        }
        let id=UUID()
        let source=makeListener()
        micID=id
        ignoreAudioThrough=nil
        listener=source
        continuous=true
        listening=false
        error=false
        voiceHint=""
        if !unified {voiceHistory=[]}
        paused=[];heard="";level=0
        if !busy {status="正在准备持续听写…"}
        bindStopKey()
        listeningTask=Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await source.listen { [weak self] event in
                    guard let self,self.continuous,self.micID==id else {return}
                    self.receive(event)
                }
                guard let self,self.micID==id else {return}
                self.closeListener()
                if !self.busy {self.status="听写已结束"}
            } catch {
                guard let self,self.micID==id else {return}
                self.closeListener()
                let message=error is CancellationError ? "收音已停止，请重新开启。" : error.localizedDescription
                self.voiceHint=message
                if !self.busy {self.status=message;self.error=true}
            }
        }
    }
    private func receive(_ event:VoiceEvent) {
        switch event {
        case .ready:
            utteranceStarted=nil;utteranceOwner=nil;speechInSettings=false;session?.endSpeech()
            listening=true;voiceHint=""
            if !busy {status="持续听写中 · 说完停顿约 0.4–0.8 秒"}
        case .began(let time):
            utteranceStarted=listening ? time:nil
            speechInSettings=unified && settings
            if unified && listening && busy && !settings {
                utteranceOwner=token
                session?.beginSpeech()
            }
        case .level(let l):
            // The assistant HUD only animates when crossing this threshold.
            if listening && (!unified || (level>0.04) != (l>0.04)) {level=l}
        case .notice(let note):
            utteranceStarted=nil;utteranceOwner=nil;speechInSettings=false;session?.endSpeech()
            dropPreviewRead()
            heard="";voiceHint=note
        case .partial(let text):
            guard listening,!unified || !settings else {return}
            // Only .began can hold dispatch. Late preview fragments do not
            // start a new utterance or rebind a cancelled one.
            if unified && (speechInSettings || (utteranceOwner != nil && utteranceOwner != token)) {return}
            if heard != text {heard=text}
            if !text.isEmpty,boardMode,fast,route == .local,!busy,previewRead==nil {
                previewRead=Task {try Task.checkCancellation();return try await self.readBoard()}
            }
        case .phrase(let text,let end):
            let start=utteranceStarted
            utteranceStarted=nil
            let owner=utteranceOwner,speaking=session
            utteranceOwner=nil
            defer {speechInSettings=false;speaking?.endSpeech();dropPreviewRead()}
            heard=""
            let instruction=text.trimmingCharacters(in:.whitespacesAndNewlines)
            guard listening,!instruction.isEmpty else {return}
            if unified {
                // A delayed transcription that began before a button stop
                // cannot resurrect the cancelled task or amend a new one.
                if let owner,owner != token {return}
                if let cutoff=ignoreAudioThrough,end<=cutoff {return}
                let fresh=waitingSince.map { mark in
                    guard let start else {return false}
                    return start>=mark && start<=end
                } ?? false
                if handleAssistantCommand(instruction,fresh:fresh,spokenEnd:end) {return}
                guard !settings,!speechInSettings else {voiceHint="设置期间暂停提交听写。";return}
                submitToAssistant(instruction,source:.mic,tail:max(0,now()-end),mayReply:fresh)
                return
            }
            guard instruction.utf16.count<=512,!agentMode || !instruction.contains(apiKey) else {
                voiceHint="这句过长或包含密钥，未加入队列。";return
            }
            if let control=VoiceControl.parse(instruction) {
                handleVoiceControl(control,started:start,ended:end)
                return
            }
            guard queuedPhrases.count<10 else {voiceHint="已有 10 条排队，这句未加入。请稍后重说。";return}
            voiceHint=""
            queuedPhrases.append(QueuedPhrase(text:instruction,tail:max(0,now()-end)))
            startNextPhrase()
        }
    }
    // Routing stays local even with a full queue. An utterance used for
    // review never becomes a task, a history item, or a cloud request.
    func removeQueuedPhrase(_ id:UUID) {
        guard let index=queuedPhrases.firstIndex(where:{$0.id==id}) else {return}
        queuedPhrases.remove(at:index)
        voiceHint="已移除一条待办。"
    }
    func clearVoiceQueue() {
        guard unified || continuous else {return}
        let count=queuedPhrases.count
        queuedPhrases.removeAll()
        voiceHint=count==0 ? "没有排队的任务。" : "已清空 \(count) 条待办。"
    }
    private func invalidateVoiceApproval() {
        approvalExpiry?.cancel()
        approvalExpiry=nil
        codeStarted=nil
        confirmationCode=""
    }
    private func updateVoiceApproval() {
        invalidateVoiceApproval()
        guard voiceConfirmationEnabled,agentMode,continuous,listening,busy,reviewStarted != nil,
              !approval.isEmpty,confirmation != nil else {return}
        if codeDeck.isEmpty {
            codeDeck=VoiceControl.promptCodes.shuffled()
            if codeDeck.last==lastCode {codeDeck.swapAt(0,codeDeck.count-1)}
        }
        let code=codeDeck.removeLast()
        lastCode=code
        codeStarted=now()
        confirmationCode=String(code)
        let owner=token
        approvalExpiry=Task { [weak self] in
            do {try await Task.sleep(for:.milliseconds(Controller.validForMS))} catch {return}
            guard let self,self.token==owner,self.confirmationCode==String(code) else {return}
            self.invalidateVoiceApproval()
            self.voiceHint="本条语音确认码已过期，请点确认或取消本条。"
        }
    }
    private func handleVoiceControl(_ action:VoiceControl,started:Double?,ended:Double) {
        let time=now()
        func fresh(after stamp:Double?) -> Bool {
            guard let stamp,let started else {return false}
            return started>=stamp && started<=ended && ended<=time && ended-started<=6_000 && time-ended<=4_000
        }
        switch action {
        case .stop: stop()
        case .mute: toggleListening()
        case .clear: clearVoiceQueue()
        case .skip:
            guard confirmation != nil,!approval.isEmpty,fresh(after:reviewStarted) else {
                voiceHint="请在待核对任务出现后说「取消本条」。";return
            }
            skipVoiceTask()
        case .invalidConfirmation:
            voiceHint=confirmationCode.isEmpty ? "未确认任务。请核对当前任务。" : "未确认。请单独说「确认」和本条两位码。"
        case .confirm(let code):
            guard voiceConfirmationEnabled,agentMode,continuous,listening,busy,
                  let stamp=codeStarted,time-stamp<=Self.validForMS,
                  confirmation != nil,!approval.isEmpty,command.trimmingCharacters(in:.whitespacesAndNewlines)==approval,
                  !confirmationCode.isEmpty,confirmationCode==code,fresh(after:stamp) else {
                voiceHint=confirmationCode.isEmpty ? "当前没有可用的语音确认码。" : "未确认。请核对任务后再读本条确认码。"
                return
            }
            resolve(true)
        }
    }
    func submitDraft() {
        let message=draft.trimmingCharacters(in:.whitespacesAndNewlines)
        guard unified,!settings,!message.isEmpty else {return}
        if handleAssistantCommand(message) {draft="";return}
        guard !apiKey.isEmpty else {settings=true;return}
        guard submitToAssistant(message,source:.text,tail:0) else {return}
        draft=""
    }
    @discardableResult private func submitToAssistant(_ text:String,source:Input,tail:Double,mayReply:Bool=true) -> Bool {
        guard !apiKey.isEmpty,!text.contains(apiKey),text.utf16.count<=16_000 else {
            voiceHint="请检查密钥和任务长度。不要把密钥写进任务。";return false
        }
        let phrase=QueuedPhrase(text:text,tail:tail,input:source)
        voiceHint=""
        if busy {
            guard let session else {return false}
            let question=needsReply && mayReply ? waitReason : nil
            session.amend(text,question:question)
            amendments.append(phrase)
            // A changed instruction supersedes a pending question, but user
            // input still owns the desktop until the idle interval expires.
            if !waitReason.isEmpty && (!autoResume || permissionNeeded) {
                resumeRequested=true
                needsReply=false
                wakeUserWait()
            }
            status="已收到补充，正在调整任务…"
        } else {
            session=AssistantSession(finishingTool:finishingTool)
            amendments=[]
            startPhrase(phrase)
            if utteranceStarted != nil && utteranceOwner==nil && !speechInSettings {
                utteranceOwner=token
                session?.beginSpeech()
            }
        }
        return true
    }
    // Dedicated commands only. “停止播放音乐” is an ordinary instruction.
    private func handleAssistantCommand(_ text:String,fresh:Bool=true,spokenEnd:Double?=nil) -> Bool {
        var command=text.filter{!$0.isWhitespace}
        if let end=command.last,"。！!.".contains(end) {command.removeLast()}
        switch command {
        case "全部停止","停止全部任务","停止所有任务":
            stop();return true
        case "停止","停止任务","停止执行","停止当前任务","取消本条","取消任务","取消当前任务","停下","停一下","别做了":
            cancelCurrent(through:spokenEnd);return true
        case "继续","继续执行","继续任务":
            guard !waitReason.isEmpty,!needsReply else {return false}
            if fresh {resumeAssistant()}
            return true
        case "关闭麦克风":
            if continuous {toggleListening()}
            return true
        case "清空队列":return true
        default:return false
        }
    }
    func cancelCurrent(through spokenEnd:Double?=nil) {
        guard unified,busy,let phrase=activePhrase else {return}
        if listening {ignoreAudioThrough=spokenEnd ?? now()}
        cancelAction()
        status="已停止当前任务";error=false
        remember(phrase,status,answers:[])
    }
    func resumeAssistant() {
        guard unified,busy,!waitReason.isEmpty,!needsReply else {return}
        if permissionNeeded && !accessCheck() {return}
        resumeRequested=true
        wakeUserWait()
    }
    private func wakeUserWait() {
        let pending=waitingForUser
        waitingForUser=nil
        pending?.resume()
    }
    private func resetWait() {
        wakeUserWait()
        waitReason="";autoResume=false;needsReply=false;permissionNeeded=false
        waitingSince=nil;resumeRequested=false
    }
    private func waitForAssistant(_ reason:AssistantPause,id:UUID) async throws {
        guard token==id else {throw CancellationError()}
        let start=now()
        let wasMonitoring=monitoringInput
        monitoringInput=false
        takeover.disarm()
        defer {
            if token==id {
                currentReview+=now()-start
                resetWait()
            }
        }
        if waitingSince==nil {waitingSince=now()}
        switch reason {
        case .input:giveControl()
        case .access:
            autoResume=true;permissionNeeded=true
            waitReason="正在等待辅助功能权限，授权后关闭设置即可继续。"
        case .manual(let message):waitReason=message
        case .question(let question):needsReply=true;waitReason=question
        }
        status=waitReason
        if agentEvents.last != status {agentEvents.append(status)}
        while true {
            try Task.checkCancellation()
            guard token==id else {throw CancellationError()}
            let ready:Bool
            switch reason {
            case .input:ready=resumeRequested || takeover.idleMS>=takeoverQuietMS
            case .access:ready=resumeRequested || (accessCheck() && takeover.idleMS>=takeoverQuietMS)
            case .question,.manual:ready=resumeRequested
            }
            if ready && !settings {break}
            if !autoResume && !ready {
                await withCheckedContinuation {waitingForUser=$0}
            } else {
                try await Task.sleep(for:.milliseconds(permissionNeeded ? 250 : 80))
            }
        }
        if wasMonitoring {try armForTools(id)}
        status="继续处理原任务…"
    }
    private func armForTools(_ id:UUID) throws {
        try Task.checkCancellation()
        guard token==id else {throw CancellationError()}
        try takeover.guardDispatch()
        guard !monitoringInput else {return}
        monitoringInput=true
        takeover.arm { [weak self] _ in
            Task { @MainActor in
                guard let self,self.token==id,self.takeover.tripped else {return}
                self.giveControl()
            }
        }
    }
    private func runAssistant(_ phrase:QueuedPhrase) async throws -> Timing {
        guard let session else {throw CancellationError()}
        let id=token
        let key:() -> String={ [weak self] in self?.apiKey ?? "" }
        currentReview=0
        permissionNeeded=false
        status="DeepSeek 正在处理…"
        phraseExecuting=true
        func progress(_ message:String) {
            guard token==id,busy,!Task.isCancelled,!message.isEmpty else {return}
            status=message
            if agentEvents.last != message {agentEvents.append(message)}
        }
        var baseline=takeover.baseline()
        let tools=AssistantTools(task:{([phrase.text]+session.updates.map(\.text)).joined(separator:"\n")},
                key:key,gate:takeover,lastApp:lastExternal,
                begin:{[weak self] in
                    guard let self else {throw CancellationError()}
                    let first = !self.monitoringInput
                    try self.armForTools(id)
                    if first && self.takeover.interacted(since:baseline) {throw AssistantPause.input}
                },access:{ [weak self] in
                    guard let self,self.token==id else {throw CancellationError()}
                    guard self.accessCheck() else {throw AssistantPause.access}
                },progress:progress)
        let agent=AssistantAgent(tools,session:session,key:key,gate:takeover,decide:assistantDecide,pause:{ [weak self] reason in
            guard let self else {throw CancellationError()}
            try await self.waitForAssistant(reason,id:id)
            baseline=self.takeover.baseline()
        })
        let recent=voiceHistory.prefix(3).reversed().map{AssistantTurn(task:$0.contextInstruction,result:$0.summary)}
        let execution=try await agent.run(phrase.text,recent:recent,input:phrase.input,progress:progress)
        var timing=execution.timing
        try Task.checkCancellation()
        guard token==id else {throw CancellationError()}
        agentAnswers=execution.answers
        timing.review=currentReview
        timing.voice=phrase.tail
        timing.total=max(0,timing.total-currentReview)+phrase.tail
        timing.full=timing.total
        timing.press=max(0,timing.press-currentReview)
        if timing.ok {presentResult?(timing.outcome,execution.screenshot)}
        return timing
    }
    private func startNextPhrase() {
        guard !unified,continuous,listening,!busy,!queuedPhrases.isEmpty else {return}
        startPhrase(queuedPhrases.removeFirst())
    }
    private func startPhrase(_ phrase:QueuedPhrase) {
        let early=previewRead
        previewRead=nil
        speculative=early
        activePhrase=phrase
        command=phrase.text
        if agentMode {agentAnswers=[];agentEvents=[]}
        skipRequested=false
        phraseExecuting=false
        launch {
            let id=self.token
            do {
                let timing:Timing
                if self.unified {timing=try await self.runAssistant(phrase)}
                else {timing=try await self.run(.mic,transcribedTail:phrase.tail,boardPreview:early)}
                try Task.checkCancellation()
                guard self.token==id else {return}
                // Conversation history owns the reply. Timing samples must
                // not keep a second copy after the conversation rolls over.
                var sample=timing
                if self.unified {sample.outcome=""}
                self.history.insert(sample,at:0)
                self.status=timing.outcome;self.error = !timing.ok
                self.remember(phrase,timing.outcome,answers:self.agentMode ? self.agentAnswers : [])
            } catch {
                guard self.token==id,!Task.isCancelled else {return}
                let message=self.skipRequested ? "已取消本条" : error.localizedDescription
                self.status=message;self.error = !self.skipRequested
                self.remember(phrase,message,answers:[])
            }
        }
    }
    private func remember(_ phrase:QueuedPhrase,_ summary:String,answers:[AgentAnswer]) {
        voiceHistory.insert(VoiceTurn(phrase:phrase,updates:amendments,summary:summary,answers:answers),at:0)
        if voiceHistory.count>10 {voiceHistory.removeLast()}
    }
    func skipVoiceTask() {
        guard continuous,!approval.isEmpty,confirmation != nil else {return}
        skipRequested=true
        resolve(false)
    }
    private func closeListener() {
        micID=UUID()
        utteranceStarted=nil;utteranceOwner=nil;session?.endSpeech()
        continuous=false;listening=false
        voiceConfirmationEnabled=false
        invalidateVoiceApproval()
        listener?.cancel();listener=nil
        listeningTask?.cancel();listeningTask=nil
        dropPreviewRead()
        heard="";level=0;voiceHint=""
        if unified {
            if !busy {releaseKey()}
            return
        }
        queuedPhrases.removeAll()
        if busy && (!phraseExecuting || !approval.isEmpty || launchTicks>0) {cancelAction()}
        if !busy {releaseKey()}
    }
    func stop() {
        queuedPhrases.removeAll();permissionNeeded=false
        closeListener()
        cancelAction()
        status="已停止";error=false
    }
    private func cancelAction() {
        if session?.runningTool==true {finishingTool=task}
        session?.cancel();session=nil
        token=UUID(); task?.cancel(); task=nil
        resetWait()
        launchTicks=0
        if agentMode && busy {agentAnswers=[]}
        monitoringInput=false;takeover.disarm();paused=[];remaining=[];engine=nil;progress=""
        speculative?.cancel();speculative=nil
        voice?.cancel(); voice=nil; resolve(false)
        busy=false;phraseExecuting=false
        if !continuous {releaseKey();listening=false;level=0}
    }
    func resolve(_ accept:Bool) {
        reviewStarted=nil
        invalidateVoiceApproval()
        if !approval.isEmpty {voiceHint=""}
        approval="";strictApproval=false
        let c=confirmation; confirmation=nil; pending=nil; c?.resume(returning:accept)
    }
    func fail(_ e:Error) { status=e.localizedDescription; error=true }
    func launch(_ work:@escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy=true; error=false;paused=[];progress=""
        let id=UUID(); token=id
        bindStopKey()
        task=Task {
            do { try Task.checkCancellation(); try await work() }
            catch { if token==id { fail(error) } }
            if token==id {
                session=nil
                resetWait()
                monitoringInput=false;takeover.disarm();remaining=[];engine=nil;progress=""
                speculative=nil;busy=false;task=nil;voice=nil;phraseExecuting=false
                if !continuous {releaseKey();listening=false;level=0}
                if continuous && !unified {startNextPhrase()}
            }
        }
    }
    func start(_ input:Input, count:Int=1) {
        if input == .mic {toggleListening();return}
        if unified {if input == .text {submitDraft()};return}
        guard !busy,!continuous else {return}
        voiceHint=""
        if agentMode {
            guard input != .sample,count==1 else {return}
            agentAnswers=[]
            agentEvents=[]
            guard accessCheck() else {
                status="请先授权辅助功能 · 尚未调用模型";settings=true;return
            }
            guard !apiKey.isEmpty else {settings=true;return}
        }
        if route == .deep && apiKey.isEmpty && (boardMode || input == .sample) { settings=true; return }
        if input == .sample && !videoDemo { choose(nil) }
        launch {
            for i in 1...count {
                try Task.checkCancellation()
                if input == .sample {
                    let old=self.feed.revision
                    self.shuffle()
                    if self.videoDemo {
                        self.sourceWindow?.displayIfNeeded()
                        for _ in 0..<40 where self.feed.revision==old {
                            try await Task.sleep(for:.milliseconds(50))
                        }
                        guard self.feed.revision != old else {throw Issue("视频源尚未更新，请重试。")}
                    }
                    self.status="第 \(i) / \(count) 轮"
                    try await Task.sleep(for:.milliseconds(160))
                    if self.videoDemo {
                        for _ in 0..<8 {
                            let version=self.feed.revision
                            try await Task.sleep(for:.milliseconds(140))
                            if self.feed.revision==version { break }
                        }
                    }
                }
                let t=try await self.run(input)
                try Task.checkCancellation()
                self.history.insert(t,at:0)
                self.status=t.outcome
                self.error = !t.ok
                if !t.ok { break }
            }
        }
    }
    private func captureBoard() throws -> Observation {
        if videoDemo,let target {
            return Observation(png:try feed.snapshot(target).png,demo:true)
        }
        return try board.observe()
    }
    private func readBoard() async throws -> BoardRead {
        let began=now(), revision=activeBoard.revision, snapshotVersion=feed.revision
        let frame=try captureBoard()
        let planned=now()
        let names:[String],model:String,usage:DeepSeek.Usage?
        if route == .deep { (names,model,usage)=try await DeepSeek.readBoard(frame,apiKey) }
        else {names=try await LocalOCR.readBoard(frame); model="Apple Vision";usage=nil}
        try Task.checkCancellation()
        return BoardRead(names:names,model:model,usage:usage,capture:planned-began,plan:now()-planned,began:began,revision:revision,videoVersion:snapshotVersion)
    }
    func run(_ input:Input,transcribedTail:Double?=nil,boardPreview:Task<BoardRead,Error>?=nil) async throws -> Timing {
        var t=Timing(route:route,input:input,external:!boardMode)
        let window=target
        let start: Double
        let parallel=boardMode && input != .text && (fast || (input == .mic && route == .deep))
        let originalLayout=activeBoard.revision, originalInput=activeBoard.interactions
        var frameID=feed.revision
        if videoDemo {try feed.check(frameID)}
        var early=boardPreview
        defer {early?.cancel()}
        if !continuous {level=0}
        if let transcribedTail {
            // Time spent in a queue or reviewing another task is not ASR latency.
            t.voice=transcribedTail
            start=now()-transcribedTail
        } else if input != .text {
            let recognizer=Voice()
            voice=recognizer; command=""; status="正在准备听写…"
            let (words,end)=try await recognizer.recognize(sample:input == .sample) { [weak self] s,l in
                guard let self,self.voice===recognizer else {return}
                if l<0 { self.command=s }
                else {
                    if !s.isEmpty { self.status=self.agentMode && l==0 && s.contains("自动执行") ? "请说话，停顿后核对任务" : s }
                    self.listening=true; self.level=l
                    if parallel && l>0.081 && early==nil {
                        self.status="正在听写，同时识别练习板…"
                        early=Task { try Task.checkCancellation(); return try await self.readBoard() }
                        self.speculative=early
                    }
                }
            }
            try Task.checkCancellation()
            voice=nil; listening=false; level=0; command=words
            start=end; t.voice=now()-start
        } else { start=now() }
        if agentMode {return try await runAgent(input,voiceTail:t.voice)}
        if let window,!videoDemo {
            let steps=try Operation.plan(command)
            return try await external(window,steps,start,t)
        }
        if transcribedTail != nil {phraseExecuting=true}
        let steps=try Spoken.steps(command)
        t.count=steps.count
        status="正在定位按钮…"
        let ids:[Int]
        let version=activeBoard.revision
        if parallel || steps.count>1 {
            let read:BoardRead
            if let early {read=try await early.value} else {read=try await readBoard()}
            try Task.checkCancellation()
            frameID=read.videoVersion ?? frameID
            ids=try read.targets(steps,current:version)
            t.capture=read.capture; t.plan=read.plan; t.model=read.model; t.tokens=read.usage
            t.mode=early == nil ? "整板" : "并行"
            t.overlap=max(0,min(read.plan+read.capture,(start+t.voice)-read.began))
        } else {
            let capture=now()
            frameID=feed.revision
            let frame=try captureBoard()
            t.capture=now()-capture
            let planned=now(), decision:Decision
            if route == .deep { (decision,t.model,t.tokens)=try await DeepSeek.locate(frame,steps[0],apiKey) }
            else { (decision,t.model)=try await LocalOCR.locate(frame,steps[0]) }
            try Task.checkCancellation()
            t.plan=now()-planned
            guard let id=decision.target else {throw Issue("缺少目标编号。")}
            ids=[id]
        }
        if videoDemo {
            // The test window has a native title bar. A focus repaint can
            // change its pixels without changing any of the six controls.
            // Only this app's own immutable IDs can be revalidated locally.
            guard feed.image != nil, activeBoard.revision==originalLayout,
                  activeBoard.interactions==originalInput,
                  feed.revision==frameID || activeBoard.matches(ids,steps:steps) else {
                throw Issue("练习窗口已变化，本次点击已作废。")
            }
            t.mode="视频"+t.mode
        }
        var results=[String]()
        for (i,id) in ids.enumerated() {
            if i>0 {try await Task.sleep(for:.milliseconds(520))}
            try Task.checkCancellation()
            guard version==activeBoard.revision,activeBoard.interactions==originalInput+i else {throw Issue("布局已变化，已停止。")}
            let exec=now()
            let actual=try activeBoard.press(id)
            if i==0 { t.press=now()-exec; t.total=now()-start }
            results.append(actual)
            let expected=input == .sample ? "音乐" : Board.expected(steps[i])
            t.ok=expected == nil || actual==expected
            if !t.ok {
                t.outcome="误点「\(actual)」，预期「\(expected ?? "")」，已停止"
                break
            }
            t.outcome="已点击 "+results.joined(separator:" → ")
            status=t.outcome
        }
        t.full=now()-start
        return t
    }
    private func runAgent(_ input:Input,voiceTail:Double) async throws -> Timing {
        let id=token, instruction=command.trimmingCharacters(in:.whitespacesAndNewlines)
        guard input != .sample,!instruction.isEmpty,!apiKey.isEmpty else {throw Issue("请连接模型并输入任务。")}
        guard !instruction.contains(apiKey) else {throw Issue("请勿在任务中填写密钥。")}
        status="请核对任务，确认后交给 DeepSeek 执行。"
        let reviewStart=now()
        let accepted=await withCheckedContinuation { cont in
            confirmation=cont
            approval=instruction
            if input == .mic && continuous {
                reviewStarted=now()
                updateVoiceApproval()
            }
        }
        try Task.checkCancellation()
        guard token==id,accepted else {throw Issue("已取消本次任务。")}
        var timing=Timing(route:.deep,input:input,external:true)
        guard accessCheck() else {throw Issue("辅助功能权限不可用，尚未调用模型。")}
        // While the user releases the confirmation click, no agent exists and no
        // task data leaves the Mac. Esc and the global stop key stay registered.
        let preparedAt=now()
        repeat {
            let quiet=min(now()-preparedAt,takeover.idleMS)
            launchTicks=min(10,max(1,Int(ceil((1000-quiet)/100))))
            status=String(format:"请松开键鼠，连续空闲 %.1f 秒后开始",Double(launchTicks)/10)
            try await Task.sleep(for:.milliseconds(100))
            try Task.checkCancellation()
            guard token==id else {throw CancellationError()}
            guard now()-preparedAt<10000 else {
                launchTicks=0
                throw Issue("键鼠仍在使用，已取消，尚未调用模型。")
            }
        } while now()-preparedAt<1000 || takeover.idleMS<1000
        launchTicks=0
        guard accessCheck() else {throw Issue("辅助功能权限不可用，尚未调用模型。")}
        timing.review=now()-reviewStart
        timing.voice=voiceTail
        timing.mode="智能体"
        if input == .mic {phraseExecuting=true}
        status="DeepSeek 正在规划任务…"
        takeover.arm { [weak self] _ in
            Task { @MainActor in
                guard let self,self.token==id,self.takeover.tripped else {return}
                self.giveControl()
            }
        }
        defer {if token==id {takeover.disarm()}}
        do {
            try takeover.guardDispatch()
            let agent=BrowserAgent(key:apiKey,gate:takeover)
            let report=try await agent.run(instruction) { [weak self] message in
                guard let self,self.token==id,self.busy,!message.isEmpty else {return}
                self.status=message
                if self.agentEvents.last != message {self.agentEvents.append(message)}
            }
            try Task.checkCancellation()
            guard id==token else {throw CancellationError()}
            timing.plan=report.modelMS
            timing.press=max(0,report.totalMS-report.modelMS)
            timing.total=voiceTail+report.totalMS
            timing.full=timing.total
            timing.count=report.steps
            timing.model=report.model
            timing.tokens=report.usage
            timing.outcome=report.summary
            timing.ok=true
            agentAnswers=report.answers+report.examined
            return timing
        } catch {
            if token==id && takeover.tripped {giveControl()}
            throw error
        }
    }
    private func external(_ window:SCWindow,_ actions:[Operation],_ start:Double,_ original:Timing) async throws -> Timing {
        var t=original
        t.count=actions.count
        let id=token
        let engine=Executor(feed,index,takeover)
        self.engine=engine
        var outcomes=[String]()
        let navigationOnly=actions.allSatisfy(\.canContinue)
        for (i,op) in actions.enumerated() {
            try Task.checkCancellation()
            progress="第 "+String(i+1)+" / "+String(actions.count)+" 步"
            status="重新观察 · "+op.title
            if i>0 {try await Task.sleep(for:.milliseconds(160))}
            remaining=Array(actions[i...])
            let began=now()
            let plan:Prepared
            do {
                let request:Executor.FrameConsent?
                if original.input == .mic && route == .deep {
                    request={ [weak self] in
                        guard let self,self.token==id else {throw CancellationError()}
                        self.takeover.disarm()
                        let review=now()
                        self.status="本机未找到控件，请核对是否允许发送画面。"
                        let accepted=await withCheckedContinuation { pending in
                            self.confirmation=pending
                            if self.continuous {self.reviewStarted=now()}
                            self.approval="允许向 DeepSeek 发送所选窗口一帧画面及「"+op.title+"」进行定位？"
                        }
                        try Task.checkCancellation()
                        guard accepted,self.token==id else {throw Issue("已取消识屏，未发送画面。")}
                        return now()-review
                    }
                } else {request=nil}
                plan=try await engine.prepare(op,in:window,route:route,key:apiKey,frameConsent:request)
            }
            catch {if token==id && takeover.tripped { giveControl() }; throw error}
            try Task.checkCancellation()
            t.capture+=plan.capture
            t.review+=plan.consentMS
            t.plan+=max(0,now()-began-plan.capture-plan.consentMS)
            t.mode=plan.path; t.model=plan.model
            if let usage=plan.usage {
                t.tokens=DeepSeek.Usage(prompt_tokens:(t.tokens?.prompt_tokens ?? 0)+usage.prompt_tokens,
                                      completion_tokens:(t.tokens?.completion_tokens ?? 0)+usage.completion_tokens)
            }
            if i==0 || !navigationOnly {
                takeover.disarm()
                let wait=now()
                status=progress+" · 请核对目标"
                let accept=await withCheckedContinuation { cont in
                    confirmation=cont
                    if continuous {reviewStarted=now()}
                    strictApproval=plan.button != nil
                    pending=plan.position
                    approval=navigationOnly ? actions.map(\.title).joined(separator:" → ") : op.title
                    if let b=plan.button, !b.title.isEmpty {approval += " · "+b.title}
                }
                try Task.checkCancellation()
                guard accept else {throw Issue("画面已更新，未执行这一步。")}
                t.review+=now()-wait
                takeover.arm { [weak self] _ in
                    Task { @MainActor in
                        guard let self,self.token==id,self.takeover.tripped else {return}
                        self.giveControl()
                    }
                }
            }
            if original.input == .mic {phraseExecuting=true}
            let exec=now()
            status=progress+" · "+op.title
            do {
                let outcome=try await engine.execute(plan)
                try Task.checkCancellation()
                outcomes.append(outcome)
            } catch {
                if token==id && takeover.tripped {giveControl()}
                throw error
            }
            t.press+=now()-exec
            if i==0 {t.total=now()-start-t.review}
        }
        t.full=now()-start-t.review;t.ok=true
        t.outcome="已执行 "+String(actions.count)+" 步 · "+(outcomes.last ?? "")
        return t
    }
    func export() {
        let save=NSSavePanel(); save.nameFieldStringValue="SeekDive.csv"
        guard save.runModal() == .OK,let url=save.url else {return}
        do { try ([Timing.header]+history.reversed().map(\.csv)).joined(separator:"\n").write(to:url,atomically:true,encoding:.utf8) }
        catch {fail(error)}
    }
}
