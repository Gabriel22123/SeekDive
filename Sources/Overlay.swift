import AppKit
import SwiftUI

enum SeekDiveStyle {
    static let accent=Color(red:0.25,green:0.32,blue:0.90)
    static let teal=Color(red:0.02,green:0.62,blue:0.53)
    static let surface=Color(nsColor:.controlBackgroundColor)
    static let stroke=Color.primary.opacity(0.10)
    static let privacy="任务、近三轮对话、界面文字和已开启共享的记忆会发给 DeepSeek。开麦后逐句发送。"
}

struct StopTaskButton:View {
    @ObservedObject var c:Controller
    var body:some View {
        if c.busy {
            Button(role:.destructive){c.cancelCurrent()} label:{
                Label("停止任务",systemImage:"stop.fill")
            }.fixedSize()
                .help(c.continuous ? "停止当前任务，继续收音" : "停止当前任务")
        }
    }
}

struct StopAllButton:View {
    @ObservedObject var c:Controller
    var body:some View {
        if c.continuous {
            Button(role:.destructive){c.stop()} label:{
                Label("全部停止",systemImage:"stop.circle")
            }.fixedSize()
                .help(c.stopKeyActive ? "停止任务并关麦（⌘. 或全局 ⌃⇧.）" : "停止任务并关麦（⌘.）")
        }
    }
}

struct TaskPause:View {
    @ObservedObject var c:Controller
    private var hint:String {
        if c.needsReply {return "直接打字或说话补充"}
        if c.permissionNeeded {return "系统授权生效后自动继续"}
        return c.autoResume ? "键鼠空闲后自动继续" : "点「继续」或说「继续」恢复任务"
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            Label(c.needsReply ? "等你补充" : "已暂停",
                  systemImage:c.needsReply ? "text.bubble" : "pause.circle.fill")
                .font(.headline).foregroundStyle(SeekDiveStyle.accent)
            ScrollView {
                Text(verbatim:c.waitReason)
                    .font(.system(size:15,weight:.medium))
                    .lineSpacing(3).textSelection(.enabled)
                    .fixedSize(horizontal:false,vertical:true)
                    .frame(maxWidth:.infinity,alignment:.leading)
            }.scrollIndicators(.visible).id(c.waitReason)
            HStack(spacing:10) {
                Text(hint).foregroundStyle(.secondary).font(.callout)
                Spacer()
                if c.permissionNeeded {
                    Button("打开设置"){c.settings=true}.buttonStyle(.borderedProminent)
                } else if !c.needsReply {
                    Button("继续"){c.resumeAssistant()}.buttonStyle(.borderedProminent)
                }
            }.controlSize(.large)
        }.padding(17)
            .background(SeekDiveStyle.accent.opacity(0.06),in:RoundedRectangle(cornerRadius:16))
            .overlay(RoundedRectangle(cornerRadius:16).stroke(SeekDiveStyle.accent.opacity(0.34)))
    }
}

struct TaskComposer:View {
    @ObservedObject var c:Controller
    var focusOnAppear=true
    @FocusState private var focused:Bool
    private var canSend:Bool {
        !c.settings && !c.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    }
    private var placeholder:String {
        if c.needsReply {return "回答问题，或修改当前任务"}
        return c.busy ? "补充或修改当前任务" : "输入任务，或点麦克风说话"
    }
    private var sendTitle:String {
        if c.needsReply {return "发送回答"}
        return c.busy ? "更新当前任务" : "发送任务"
    }

    private func send() {
        guard canSend else {return}
        c.submitDraft()
        if !c.settings {focused=true}
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            VStack(alignment:.leading,spacing:13) {
                if c.continuous {
                    ListeningLine(c:c)
                    Divider()
                }
                HStack(alignment:.center,spacing:12) {
                    Button {c.toggleListening()} label:{
                        Image(systemName:c.continuous ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size:18,weight:.semibold))
                            .foregroundStyle(c.continuous ? Color.white : SeekDiveStyle.accent)
                            .frame(width:42,height:42)
                            .background(c.continuous ? Color.red : SeekDiveStyle.accent.opacity(0.10),in:Circle())
                    }.buttonStyle(.plain).disabled(c.settings && !c.continuous)
                        .accessibilityLabel(c.continuous ? "关闭麦克风" : "打开麦克风")
                        .help(c.continuous ? "关闭麦克风，保留当前任务" : "持续听写，停顿后自动发送")
                    TextField(placeholder,text:$c.draft,axis:.vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.plain).font(.system(size:17))
                        .focused($focused).disabled(c.settings)
                        .onSubmit {send()}
                    Button {send()} label:{
                        Image(systemName:"arrow.up")
                            .font(.system(size:17,weight:.bold))
                            .foregroundStyle(.white)
                            .frame(width:42,height:42)
                            .background(canSend ? SeekDiveStyle.accent : Color.secondary.opacity(0.35),in:Circle())
                    }.buttonStyle(.plain).disabled(!canSend)
                        .accessibilityLabel(sendTitle)
                        .help(sendTitle)
                }
            }.padding(14)
                .background(SeekDiveStyle.surface,in:RoundedRectangle(cornerRadius:23))
                .overlay(RoundedRectangle(cornerRadius:23)
                    .stroke(c.continuous ? SeekDiveStyle.teal.opacity(0.6) : focused ? SeekDiveStyle.accent.opacity(0.45) : SeekDiveStyle.stroke))
                .shadow(color:Color.black.opacity(0.045),radius:8,y:3)
            if !c.voiceHint.isEmpty {
                Text(verbatim:c.voiceHint).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).help(c.voiceHint)
            }
            Label(SeekDiveStyle.privacy,systemImage:"lock.shield")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true)
        }.onAppear {focused = focusOnAppear && !c.settings}
            .onChange(of:c.settings) {_,presented in if !presented {focused=true}}
    }
}

private struct ListeningLine:View {
    @ObservedObject var c:Controller
    var body:some View {
        HStack(spacing:9) {
            Image(systemName:"waveform").foregroundStyle(SeekDiveStyle.teal)
                .symbolEffect(.variableColor.iterative, isActive:c.listening && c.level>0.04)
            Text(c.listening ? "正在听写" : "准备收音").font(.callout.bold())
                .foregroundStyle(SeekDiveStyle.teal)
            if c.heard.isEmpty {
                Text(c.busy ? "直接说出补充或修改" : "停顿后自动发送").font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal,showsIndicators:false) {
                        Text(verbatim:c.heard).lineLimit(1).fixedSize().id("spoken")
                    }.frame(height:19).help(c.heard)
                        .onChange(of:c.heard,initial:true) {_,_ in proxy.scrollTo("spoken",anchor:.trailing)}
                }
            }
            Spacer(minLength:0)
        }.frame(height:20)
    }
}

// The handle accepts a click even while the target app has keyboard focus.
// A drag only moves the window. It must not also expand on mouse-up.
private struct CapsuleHandle:NSViewRepresentable {
    let expand:()->Void
    final class HitArea:NSView {
        var expand:(()->Void)?
        private var start:NSPoint?
        private var origin=NSPoint.zero
        private var dragging=false
        override var mouseDownCanMoveWindow:Bool {false}
        override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
        override func mouseDown(with event:NSEvent) {
            guard let window else {return}
            start=NSEvent.mouseLocation
            origin=window.frame.origin
            dragging=false
        }
        override func mouseDragged(with event:NSEvent) {
            guard let start,let window else {return}
            let point=NSEvent.mouseLocation
            let dx=point.x-start.x,dy=point.y-start.y
            guard dragging || hypot(dx,dy)>3 else {return}
            dragging=true
            var next=NSPoint(x:origin.x+dx,y:origin.y+dy)
            if let screen=(NSScreen.screens.first {$0.frame.contains(point)} ?? window.screen)?.visibleFrame {
                next.x=max(screen.minX,min(next.x,screen.maxX-window.frame.width))
                next.y=max(screen.minY,min(next.y,screen.maxY-window.frame.height))
            }
            window.setFrameOrigin(next)
        }
        override func mouseUp(with event:NSEvent) {
            defer {start=nil;dragging=false}
            if start != nil,!dragging,bounds.contains(convert(event.locationInWindow,from:nil)) {expand?()}
        }
    }
    func makeNSView(context:Context)->HitArea {let view=HitArea();view.expand=expand;return view}
    func updateNSView(_ view:HitArea,context:Context) {view.expand=expand}
}

private struct StepIndicator:View {
    let tint:Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinning=false
    var body:some View {
        ZStack {
            Circle().stroke(tint.opacity(0.25),lineWidth:2.2)
            Circle().trim(from:0.04,to:0.65).stroke(tint,style:StrokeStyle(lineWidth:2.2,lineCap:.round))
                .rotationEffect(.degrees(spinning ? 360 : 0))
                .onAppear {
                    guard !reduceMotion else {return}
                    withAnimation(.linear(duration:1.15).repeatForever(autoreverses:false)) {spinning=true}
                }
        }.frame(width:17,height:17)
    }
}

struct CompactBar:View {
    @ObservedObject var c:Controller
    static let gradient=LinearGradient(colors:[Color(red:0.14,green:0.15,blue:0.22),Color(red:0.075,green:0.08,blue:0.115)],
                                       startPoint:.topLeading,endPoint:.bottomTrailing)
    private var waiting:Bool {!c.waitReason.isEmpty}
    private var working:Bool {c.busy && !waiting}
    private var color:Color {
        if waiting {return Color(red:1,green:0.77,blue:0.37)}
        if c.error {return Color(red:1,green:0.52,blue:0.51)}
        if c.listening && !working {return Color(red:0.32,green:0.91,blue:0.72)}
        return Color(red:0.65,green:0.69,blue:1)
    }
    private var title:String {
        if c.needsReply {return "等你补充"}
        if c.permissionNeeded {return "等待系统授权"}
        if !c.waitReason.isEmpty {return c.autoResume ? "已暂停 · 空闲后继续" : "已暂停 · 点按展开"}
        if working {return c.status}
        if c.error {return "需要处理"}
        if c.continuous {return c.listening ? "正在听写" : "准备收音"}
        if c.status=="已停止" || c.status=="已停止当前任务" {return c.status}
        if c.voiceHistory.first?.summary==c.status {return "任务完成"}
        return "SeekDive"
    }
    private var detail:String {
        if !c.heard.isEmpty {return c.heard}
        if !c.waitReason.isEmpty {return c.waitReason}
        if c.busy {return c.displayedInterventions.last ?? c.displayCommand}
        if !c.voiceHint.isEmpty {return c.voiceHint}
        if c.error || c.voiceHistory.first?.summary==c.status {return c.status}
        if !c.draft.isEmpty {return c.draft}
        if c.apiKey.isEmpty {return "点按展开并连接 DeepSeek"}
        return c.continuous ? "说出任务，停顿后自动发送" : "点按展开 · 拖动移位"
    }
    var body:some View {
        HStack(spacing:8) {
            HStack(spacing:11) {
                ZStack {
                    Circle().fill(color.opacity(0.13))
                    if working {
                        StepIndicator(tint:color)
                    } else {
                        Image(systemName:waiting ? "pause.fill" : c.error ? "exclamationmark" : "waveform")
                            .font(.system(size:16,weight:.semibold)).foregroundStyle(color)
                            .symbolEffect(.variableColor.iterative,isActive:c.listening && c.level>0.04 && !waiting)
                    }
                }.frame(width:35,height:35)
                VStack(alignment:.leading,spacing:3) {
                    Text(verbatim:title).font(.system(size:13,weight:.semibold,design:.rounded))
                        .foregroundStyle(.white)
                    Text(verbatim:detail).font(.system(size:11.5))
                        .foregroundStyle(.white.opacity(0.72))
                }.lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
                Image(systemName:"arrow.up.left.and.arrow.down.right")
                    .font(.system(size:11,weight:.medium)).foregroundStyle(.white.opacity(0.62))
            }.frame(maxHeight:.infinity)
                .overlay(CapsuleHandle {c.toggleHUD()})
                .accessibilityElement(children:.ignore)
                .accessibilityLabel("展开 SeekDive，"+title+"，"+detail)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {c.toggleHUD()}
                .help(title+"\n"+detail+"\n点按展开，拖动移位")
            Button {c.toggleListening()} label:{
                Image(systemName:c.continuous ? "mic.slash.fill":"mic.fill")
                    .font(.system(size:15,weight:.semibold))
                    .foregroundStyle(c.continuous ? Color(red:0.31,green:0.97,blue:0.76) : .white)
                    .frame(width:34,height:34)
                    .background(c.continuous ? SeekDiveStyle.teal.opacity(0.36) : Color.white.opacity(0.13),in:Circle())
            }.buttonStyle(.plain).accessibilityLabel(c.continuous ? "关闭麦克风":"打开麦克风")
                .help(c.continuous ? "关闭麦克风，保留任务":"打开麦克风")
            if c.busy {
                Button {c.cancelCurrent()} label:{
                    Image(systemName:"stop.fill").font(.system(size:12,weight:.bold))
                        .foregroundStyle(Color(red:1,green:0.55,blue:0.53))
                        .frame(width:34,height:34).background(Color.red.opacity(0.18),in:Circle())
                }.buttonStyle(.plain).accessibilityLabel("停止任务").help(c.continuous ? "停止当前任务，继续收音" : "停止当前任务")
            }
        }
        .padding(.horizontal,12)
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .background(Self.gradient,in:Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.16),lineWidth:1).allowsHitTesting(false))
        .environment(\.colorScheme,.dark)
    }
}
