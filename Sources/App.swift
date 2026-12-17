import SwiftUI
import AppKit
import CoreGraphics
import AVFoundation

private extension Controller {
    func restoreOfficialKey(userInitiated:Bool=false) {
        guard !savedCredential,key.isEmpty else {return}
        do {
            if let saved=try ApplicationKeyStore().load(userInitiated:userInitiated) {
                key=saved
                savedCredential=true
            }
            credentialNotice=userInitiated && !savedCredential ? "没有找到已存密钥。":""
        } catch {credentialNotice=error.localizedDescription}
    }
}

@main
struct SeekDive: App {
    @StateObject private var c:Controller = {
        let c=Controller(unified:true)
        c.restoreOfficialKey()
        return c
    }()
    @State private var pins=ResultPins()
    var body: some Scene {
        Window("SeekDive",id:"seekdive-desktop") {
            Workspace(c:c)
                .onAppear {
                    c.presentResult={ [pins] text,image in
                        let main=NSApp.windows.first { $0.canBecomeMain && !($0 is NSPanel) && !$0.isSheet && $0.isVisible }
                        pins.show(text:text,image:image,title:image==nil ? "SeekDive" : "窗口截图",avoiding:main)
                    }
                }
                .task {
                    c.enableWake()
                    _=await MicrophoneAccess.shared.requestIfNeeded()
                }
                .onDisappear {c.shutdown();pins.closeAll()}
        }.windowStyle(.hiddenTitleBar)
            .windowBackgroundDragBehavior(.enabled)
            .defaultSize(width:790,height:620)
            .windowResizability(.automatic)
            .commands {
                CommandGroup(after:.appInfo) {
                    Button(c.compact ? "展开主窗口" : "收起为小条"){c.toggleHUD()}
                        .disabled(c.settings)
                    Button("关闭所有桌面贴片"){pins.closeAll()}
                    Divider()
                    Button("停止任务"){ c.cancelCurrent() }.disabled(!c.busy)
                    Button("全部停止"){ c.stop() }.keyboardShortcut(".",modifiers:.command)
                }
                CommandGroup(replacing:.appSettings) {
                    Button("设置…"){ c.settings=true }
                        .keyboardShortcut(",",modifiers:.command)
                }
            }
    }
}

struct Workspace:View {
    @ObservedObject var c:Controller
    @AppStorage("SeekDive.pinWindow") private var pinned=true
    @State private var showingHistory=false
    @State private var presentation=MainWindowLevel.Presentation.expanded
    var body:some View {
        ZStack(alignment:.top) {
            switch presentation {
            case .compact:
                // Let AppKit size the whole window. A fixed-height root makes
                // SwiftUI add a hidden title bar to the minimum content height.
                Color.clear.overlay(alignment:.top) {
                    CompactBar(c:c)
                        .frame(width:MainWindowLevel.compactSize.width,height:MainWindowLevel.compactSize.height)
                }
            case let .moving(original,top):
                resizing(original:original,top:top)
            case .expanded:
                expanded
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
        .ignoresSafeArea(.container,edges:presentation == .expanded ? [] : .top)
        // Otherwise the scene can restore a resize hit region outside the bar.
        .windowResizeBehavior(presentation == .expanded ? .automatic : .disabled)
        .windowResizeAnchor(.top)
        .background(MainWindowLevel(pinned:pinned || c.compact,compact:c.compact,present:{presentation=$0}))
        .containerBackground(.clear,for:.window)
        .tint(SeekDiveStyle.accent)
        .sheet(isPresented:$showingHistory) { TaskHistory(c:c) }
        .sheet(isPresented:$c.settings) { SettingsPanel(c:c) }
        .onChange(of:c.settings) {_,settings in if settings {showingHistory=false}}
    }
    // Blend live views at their own layout sizes. The window supplies the
    // progress, so a dropped frame or a reversal cannot desync the two layers.
    private func resizing(original:CGSize,top:CGFloat)->some View {
        GeometryReader { proxy in
            let small=MainWindowLevel.compactSize
            let p=max(0,min(1,(original.height-proxy.size.height)/max(1,original.height-small.height)))
            let shell=RoundedRectangle(cornerRadius:18+11*p,style:.continuous)
            let detail=1-fade(p,from:0.20,to:0.60)
            let bar=fade(p,from:0.30,to:0.62)
            let fit=min(1,proxy.size.width/original.width,proxy.size.height/original.height)
            ZStack {
                Color(nsColor:.windowBackgroundColor)
                CompactBar.gradient.opacity(fade(p,from:0.48,to:0.92))
                if detail>0 {
                    expanded
                        .frame(width:original.width,height:max(1,original.height-top))
                        .padding(.top,top)
                        .scaleEffect(fit)
                        .opacity(detail)
                }
                if bar>0 {
                    CompactBar(c:c)
                        .frame(width:small.width,height:small.height)
                        .scaleEffect(0.84+0.16*fade(p,from:0.26,to:0.93))
                        .opacity(bar)
                }
            }
            .frame(width:proxy.size.width,height:proxy.size.height)
            .clipShape(shell)
            .overlay(shell.strokeBorder(.white.opacity(0.12*p*(1-p)),lineWidth:1))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    private func fade(_ value:CGFloat,from:CGFloat,to:CGFloat)->CGFloat {
        let t=max(0,min(1,(value-from)/(to-from)))
        return t*t*(3-2*t)
    }
    private var expanded:some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                Label {
                    Text("SeekDive").font(.system(size:19,weight:.bold,design:.rounded))
                } icon:{
                    Image(systemName:"waveform").font(.system(size:16,weight:.bold))
                        .foregroundStyle(.white).frame(width:31,height:31)
                        .background(SeekDiveStyle.accent.gradient,in:RoundedRectangle(cornerRadius:10))
                }
                Spacer(minLength:6)
                StopTaskButton(c:c)
                StopAllButton(c:c)
                Button {pinned.toggle()} label:{
                    Image(systemName:pinned ? "pin.fill" : "pin")
                        .foregroundStyle(pinned ? SeekDiveStyle.accent : Color.primary)
                }
                .accessibilityLabel(pinned ? "取消窗口置顶" : "窗口置顶")
                .help(pinned ? "取消置顶" : "将执行进度保持在其他窗口上方")
                Button {showingHistory=true} label:{Image(systemName:"clock.arrow.circlepath")}
                    .disabled(c.voiceHistory.isEmpty)
                    .accessibilityLabel("任务历史").help("查看任务历史")
                Button {c.toggleHUD()} label:{Image(systemName:"arrow.down.right.and.arrow.up.left")}
                    .accessibilityLabel("收起为小条").help(c.wakeReady ? "收起为小条（⌃⇧空格）" : "收起为小条")
                Button {c.settings=true} label:{
                    if c.apiKey.isEmpty {
                        Label("连接 DeepSeek",systemImage:"key")
                    } else {
                        Image(systemName:"gearshape")
                    }
                }.accessibilityLabel("设置").help("模型与权限设置")
            }.controlSize(.large).padding(.horizontal,24).padding(.top,15).padding(.bottom,14)
            Divider()
            ZStack {
                if !c.waitReason.isEmpty {
                    VStack(alignment:.leading,spacing:12) {
                        if !c.command.isEmpty {
                            Text(verbatim:c.displayCommand).font(.callout).lineLimit(2)
                                .foregroundStyle(.secondary).help(c.displayCommand)
                        }
                        if let update=c.displayedInterventions.last {
                            Label {
                                Text(verbatim:update).lineLimit(2).help(update)
                            } icon:{
                                Image(systemName:"arrow.turn.down.right")
                                    .accessibilityLabel("最新补充")
                            }.font(.callout)
                        }
                        TaskPause(c:c)
                    }.padding(.vertical,20)
                } else if c.command.isEmpty && !c.busy && !c.error && !c.permissionNeeded {
                    Welcome(c:c)
                } else {
                    TaskFeed(c:c).id(c.command)
                }
            }.frame(maxWidth:800,maxHeight:.infinity).padding(.horizontal,28)
            TaskComposer(c:c,focusOnAppear:presentation == .expanded)
                .frame(maxWidth:800)
                .padding(.top,12).padding(.horizontal,28).padding(.bottom,20)
        }.frame(minWidth:680,minHeight:548)
            .background(presentation == .expanded ? Color(nsColor:.windowBackgroundColor) : Color.clear)
    }
}

private struct Welcome:View {
    @ObservedObject var c:Controller
    var body:some View {
        VStack(spacing:14) {
            HStack(spacing:5) {
                ForEach(Array([13,25,47,32,61,41,23,35,15].enumerated()),id:\.offset) { index,value in
                    Capsule()
                        .fill(index<5 ? SeekDiveStyle.accent.gradient : SeekDiveStyle.teal.gradient)
                        .opacity(1-Double(abs(4-index))*0.12)
                        .frame(width:6,height:CGFloat(value))
                }
            }.frame(height:75).accessibilityHidden(true)
            Text(c.continuous ? (c.listening ? "请说，我在听" : "正在准备麦克风") : "想让我做什么？")
                .font(.system(size:27,weight:.semibold,design:.rounded))
            Text(c.continuous ? "停顿后自动发送，执行时可随时补充或修改。" : "打字或说出任务，执行时可以随时补充或修改。")
                .foregroundStyle(.secondary).font(.body)
            if c.wakeReady {
                Label("按 ⌃⇧空格 收起或展开窗口",systemImage:"keyboard")
                    .font(.caption).foregroundStyle(.secondary).padding(.top,4)
            }
        }.multilineTextAlignment(.center)
    }
}

private struct TaskFeed:View {
    @ObservedObject var c:Controller
    @State private var details=false
    private var latest:VoiceTurn? {
        guard !c.busy,let last=c.voiceHistory.first,last.instruction==c.command else {return nil}
        return last
    }
    var body:some View {
        ScrollViewReader { proxy in
            transcript
                .onChange(of:c.displayedInterventions.count,initial:true) { _,count in
                    if count>0 {proxy.scrollTo("progress",anchor:.center)}
                }
        }
    }
    private var transcript:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                VStack(alignment:.trailing,spacing:8) {
                    if !c.command.isEmpty {TaskBubble(text:c.displayCommand)}
                    ForEach(Array(c.displayedInterventions.enumerated()),id:\.offset) { _,message in
                        TaskBubble(text:message,supplement:true)
                    }
                }
                VStack(alignment:.leading,spacing:10) {
                    HStack(spacing:8) {
                        if c.busy {ProgressView().controlSize(.small)}
                        else {Image(systemName:c.error ? "exclamationmark.triangle.fill" : "waveform")
                            .foregroundStyle(c.error ? Color.orange : SeekDiveStyle.accent)}
                        Text("DeepSeek").font(.headline)
                        if c.busy {Text("正在执行").font(.callout).foregroundStyle(.secondary)}
                    }.id("progress")
                    let summary=c.error ? c.status : latest?.summary ?? c.status
                    Text(verbatim:summary).font(.system(size:16)).lineSpacing(4)
                        .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                    if c.permissionNeeded {
                        Button("打开设置"){c.settings=true}.buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    if !c.agentEvents.isEmpty || !c.history.isEmpty {
                        DisclosureGroup(isExpanded:$details) {
                            TaskDetails(c:c).padding(.top,6)
                        } label:{
                            Label("执行详情",systemImage:"list.bullet.indent").font(.callout).foregroundStyle(.secondary)
                        }.padding(.top,4)
                    }
                }
                let sources=latest?.answers ?? c.agentAnswers
                if !sources.isEmpty {
                    SourcesList(answers:sources)
                }
            }.padding(.vertical,24).padding(.trailing,5)
                .frame(maxWidth:.infinity,alignment:.leading)
        }.scrollIndicators(.automatic)
    }
}

private struct TaskBubble:View {
    let text:String
    var supplement=false
    var body:some View {
        HStack(alignment:.firstTextBaseline,spacing:8) {
            if supplement {
                Text("补充").font(.caption.weight(.medium))
                    .foregroundStyle(SeekDiveStyle.accent).fixedSize()
            }
            Text(verbatim:text).font(.system(size:15)).lineSpacing(3)
                .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
        }.padding(.horizontal,16).padding(.vertical,12)
            .background(SeekDiveStyle.accent.opacity(0.10),in:RoundedRectangle(cornerRadius:17))
            .frame(maxWidth:.infinity,alignment:.trailing).padding(.leading,45)
    }
}

private struct TaskDetails:View {
    @ObservedObject var c:Controller
    var body:some View {
        VStack(alignment:.leading,spacing:11) {
            ForEach(Array(c.agentEvents.enumerated()),id:\.offset) {_,message in
                HStack(alignment:.firstTextBaseline,spacing:10) {
                    Image(systemName:"circle.fill").font(.system(size:6)).foregroundStyle(SeekDiveStyle.accent)
                    Text(verbatim:message).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                }
            }
            if !c.history.isEmpty {
                Divider()
                HStack {
                    Text("近期任务耗时").font(.headline)
                    Spacer()
                    Button("导出计时数据"){c.export()}.disabled(c.busy || c.continuous)
                }
                ForEach(c.history.prefix(5)) {sample in
                    HStack {
                        Text(sample.input.rawValue)
                        Text(String(sample.count)+" 步")
                        Spacer()
                        Text(String(format:"模型 %.2f 秒",sample.plan/1000))
                        Text(String(format:"总计 %.2f 秒",sample.full/1000))
                    }.font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
            .padding(15).background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:14))
    }
}

private struct SourcesList:View {
    let answers:[AgentAnswer]
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            Text("来源 · "+String(answers.count)).font(.headline)
            ForEach(Array(answers.enumerated()),id:\.offset) {offset,answer in
                VStack(alignment:.leading,spacing:8) {
                    HStack(alignment:.firstTextBaseline,spacing:10) {
                        Text(verbatim:answer.author.isEmpty ? "来源 "+String(offset+1) : answer.author)
                            .font(.headline).textSelection(.enabled)
                        Spacer()
                        if let source=answer.link,source.scheme?.lowercased()=="https",
                           source.host?.isEmpty==false,source.user==nil,source.password==nil,
                           source.port==nil || source.port==443 {
                            Link(destination:source) {Label("打开来源",systemImage:"arrow.up.right.square")}
                                .help(source.host ?? "打开来源").fixedSize()
                        }
                    }
                    Text(verbatim:answer.excerpt).textSelection(.enabled)
                        .fixedSize(horizontal:false,vertical:true)
                    if !answer.location.isEmpty {
                        Text(verbatim:answer.location).foregroundStyle(.secondary).font(.caption)
                            .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                    }
                }.padding(15).frame(maxWidth:.infinity,alignment:.leading)
                    .background(SeekDiveStyle.surface,in:RoundedRectangle(cornerRadius:14))
                    .overlay(RoundedRectangle(cornerRadius:14).stroke(SeekDiveStyle.stroke))
            }
        }
    }
}

private struct TaskHistory:View {
    @ObservedObject var c:Controller
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Text("任务历史").font(.title2.bold())
                Spacer()
                StopTaskButton(c:c)
                Button("完成"){dismiss()}
            }
            Divider()
            ScrollView {
                LazyVStack(alignment:.leading,spacing:16) {
                    ForEach(c.voiceHistory) { turn in
                        TaskBubble(text:turn.displayInstruction)
                        Text(verbatim:turn.summary).font(.system(size:15)).lineSpacing(3)
                            .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                        if !turn.answers.isEmpty {SourcesList(answers:turn.answers)}
                        Divider()
                    }
                }.padding(.trailing,8)
            }
            if c.continuous {
                HStack {
                    Text("麦克风仍在收音，停顿后自动发送。").foregroundStyle(.secondary)
                    Spacer()
                    Button("关闭麦克风"){c.toggleListening()}
                }
            }
        }.frame(width:545,height:440).padding(24)
    }
}

private struct SettingsPanel:View {
    @ObservedObject var c:Controller
    @Environment(\.dismiss) private var dismiss
    @AppStorage("SeekDive.allowVision") private var allowVision=false
    @AppStorage("SeekDive.allowFiles") private var allowFiles=false
    @AppStorage("SeekDive.allowClipboard") private var allowClipboard=false
    @State private var key=""
    @FocusState private var editingKey:Bool
    @State private var trusted=false
    @State private var microphone=AVAuthorizationStatus.notDetermined
    @State private var microphoneHint=""
    @State private var accessHint=""
    @State private var screenHint=""
    private let currentApp=Bundle.main.bundleURL
    private let currentName=Bundle.main.object(forInfoDictionaryKey:"CFBundleName") as? String ?? "SeekDive"
    private func refresh() {
        trusted=AXIsProcessTrusted()
        microphone=AVCaptureDevice.authorizationStatus(for:.audio)
        if microphone == .authorized {microphoneHint=""}
        if trusted {accessHint=""}
    }
    private func openAccess() {
        if !trusted {
            let prompt=kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _=AXIsProcessTrustedWithOptions([prompt:true] as CFDictionary)
        }
        if let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"),
           NSWorkspace.shared.open(url) {return}
        accessHint="请打开系统设置 → 隐私与安全性 → 辅助功能。"
    }
    private func openCaptureSettings() {
        if let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
           NSWorkspace.shared.open(url) {return}
        screenHint="请打开系统设置 → 隐私与安全性 → 屏幕与系统录音。"
    }
    private func openMicrophoneSettings() {
        if let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"),
           NSWorkspace.shared.open(url) {return}
        microphoneHint="请打开系统设置 → 隐私与安全性 → 麦克风。"
    }
    private var microphoneAccess:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Label("麦克风",systemImage:"mic").font(.headline)
                Spacer()
                switch microphone {
                case .authorized:
                    Label("已授权",systemImage:"checkmark.circle.fill").foregroundStyle(SeekDiveStyle.teal)
                case .notDetermined:
                    Text("等待授权").foregroundStyle(.secondary)
                    Button("申请权限"){
                        Task {
                            _=await MicrophoneAccess.shared.requestIfNeeded()
                            refresh()
                        }
                    }
                default:
                    Text(microphone == .restricted ? "受系统限制" : "未授权").foregroundStyle(.secondary)
                    Button("打开麦克风设置"){openMicrophoneSettings()}
                }
            }
            note("点麦克风才开始收音。音频在本机转写，定稿文字会发送给 DeepSeek。")
            if !microphoneHint.isEmpty {note(microphoneHint)}
        }
    }
    private var credentials:some View {
        VStack(alignment:.leading,spacing:8) {
            Text("DeepSeek 官方 API Key").font(.headline)
            SecureField(c.savedCredential ? "已保存，输入新 Key 可替换" : "输入官方 API Key",text:$key)
                .focused($editingKey).controlSize(.large).privacySensitive()
            if c.savedCredential {
                HStack {
                    Label("已保存到本机钥匙串",systemImage:"key.fill").foregroundStyle(.secondary)
                    Spacer()
                    Button("删除已存密钥",role:.destructive){
                        do {
                            try ApplicationKeyStore().forget()
                            key="";c.key="";c.savedCredential=false;c.credentialNotice=""
                            editingKey=true
                        } catch {c.credentialNotice=error.localizedDescription}
                    }.disabled(c.busy || c.continuous)
                }.font(.callout)
            } else {
                note("由 SeekDive Credentials 从本机钥匙串静默读取，日常更新会复用同一组件。")
                if !c.credentialNotice.isEmpty {
                    Button("读取已存密钥") {
                        c.restoreOfficialKey(userInitiated:true)
                        if c.savedCredential {editingKey=false}
                    }.disabled(!key.isEmpty || c.busy)
                    note("首次切换组件时，macOS 可能要求为 SeekDive Credentials 授权。无需重新输入 API Key。")
                }
            }
            if !c.credentialNotice.isEmpty {Text(c.credentialNotice).font(.callout).foregroundStyle(.orange)}
            note("任务、近三轮对话和相关界面文字会发往 DeepSeek。开启长期记忆共享后，还会附上已保存的偏好。")
        }
    }
    private var sharing:some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Text("数据分享与剪贴板").font(.headline)
                Spacer()
                Text("默认关闭 · 更改立即生效").font(.caption).foregroundStyle(.secondary)
            }
            Toggle("向 DeepSeek 发送前台窗口的单帧截图",isOn:$allowVision)
            Toggle("向 DeepSeek 发送文档正文",isOn:$allowFiles)
            Toggle("向 DeepSeek 发送剪贴板文本或覆盖剪贴板",isOn:$allowClipboard)
            note("关闭开关会禁止对应工具的新访问，无法撤回已发送的内容。文件搜索可返回文件名和父目录名，打开窗口里的可见文字仍可能发送给模型。开启后，所有任务都可直接使用对应工具。")
            note("关闭截图分享后，有系统权限时仍可在本机截图。DeepSeek 仍会收到相关界面文字，包括从画面中识别的文字。")
        }.toggleStyle(.switch).controlSize(.small)
    }
    private var accessibilityAccess:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text("辅助功能").font(.headline)
                Spacer()
                Label(trusted ? "已授权" : "未授权",systemImage:trusted ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(trusted ? SeekDiveStyle.teal : .secondary)
            }
            note(trusted ? "当前应用可以使用辅助功能操作其他窗口。" : "请在「隐私与安全性 → 辅助功能」中开启「\(currentName)」。此处会自动更新。")
            HStack {
                Button("打开系统设置"){openAccess()}
                Button("在访达中显示应用"){NSWorkspace.shared.activateFileViewerSelecting([currentApp])}
            }
            if !trusted {
                note("若开关已开仍未识别，可移除旧项，点「在访达中显示应用」，再将当前应用拖入辅助功能列表。")
            }
            if !accessHint.isEmpty {Text(accessHint).font(.caption)}
            Text(verbatim:currentApp.path).font(.caption).textSelection(.enabled)
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }
    private var screenAccess:some View {
        VStack(alignment:.leading,spacing:8) {
            Text("屏幕录制").font(.headline)
            note("本机截图需要系统授权。是否向 DeepSeek 发送截图由上方的截图分享开关控制。")
            HStack {
                Button("申请屏幕录制权限") {
                    screenHint=CGRequestScreenCaptureAccess() ? "已获得屏幕录制权限。" : "请在系统设置中检查授权，按系统提示重新打开应用。"
                }
                Button("打开屏幕录制设置"){openCaptureSettings()}
            }
            if !screenHint.isEmpty {note(screenHint)}
        }
    }
    private func note(_ text:String)->some View {
        Text(verbatim:text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal:false,vertical:true)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text("设置").font(.title2.bold())
                Text(verbatim:currentName).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if c.continuous {Button("关闭麦克风"){c.toggleListening()}}
                StopTaskButton(c:c)
            }
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    credentials
                    Divider()
                    microphoneAccess
                    Divider()
                    sharing
                    Divider()
                    accessibilityAccess
                    Divider()
                    screenAccess
                }.padding(.trailing,12).padding(.vertical,2)
            }.scrollIndicators(.visible).frame(height:388)
            Divider()
            HStack {
                MemoryAccessButton(c:c,containsKey:{ text in
                    [c.apiKey,key.trimmingCharacters(in:.whitespacesAndNewlines)]
                        .contains { !$0.isEmpty && text.contains($0) }
                })
                Spacer()
                Button("关闭"){dismiss()}.help("放弃未应用的密钥更改，保留已保存的记忆和分享设置")
                Button(key.isEmpty && c.savedCredential ? "应用" : "保存并应用"){
                    let value=key.trimmingCharacters(in:.whitespacesAndNewlines)
                    guard !value.isEmpty else {
                        if c.savedCredential {dismiss()} else {c.credentialNotice="请先输入官方 API Key。"}
                        return
                    }
                    do {
                        try ApplicationKeyStore().save(value)
                        c.key=value;c.savedCredential=true;c.credentialNotice=""
                        key="";dismiss()
                    } catch {c.credentialNotice=error.localizedDescription}
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }.frame(width:480).padding(22)
            .onAppear {
                key=""
                refresh()
                editingKey = !c.savedCredential
            }
            .onDisappear {key=""}
            .onReceive(Timer.publish(every:1,on:.main,in:.common).autoconnect()) {_ in refresh()}
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) {_ in refresh()}
    }
}
