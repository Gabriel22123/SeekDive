import AppKit
import ScreenCaptureKit

struct Prepared {
    let operation: Operation
    let window: SCWindow
    let root: AXUIElement
    let frameVersion: UInt64
    var button: Desktop.Button?
    var position: Decision?
    var field: Control?
    var caret:Int?
    var path="AX"
    var model="macOS"
    var usage:DeepSeek.Usage?
    var capture=0.0
    var retries=0
    var consentMS=0.0
}

@MainActor final class Executor {
    let feed:WindowFeed
    let index:WindowIndex
    let gate:Takeover
    private(set) var dispatched=false
    init(_ feed:WindowFeed,_ index:WindowIndex,_ gate:Takeover) {
        self.feed=feed; self.index=index;self.gate=gate
    }
    private func focus(_ root:AXUIElement) -> AXUIElement? {
        guard let app=application(root),
              let item=Desktop.attr(app,kAXFocusedUIElementAttribute),CFGetTypeID(item)==AXUIElementGetTypeID(),
              let owner=Desktop.attr(item as! AXUIElement,kAXWindowAttribute),CFEqual(owner,root) else {return nil}
        return (item as! AXUIElement)
    }
    private func application(_ root:AXUIElement) -> AXUIElement? {
        var pid:pid_t=0
        guard AXUIElementGetPid(root,&pid) == .success,pid>0 else {return nil}
        return AXUIElementCreateApplication(pid)
    }
    private func active(_ plan:Prepared) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier==plan.window.owningApplication?.processID,
              let app=application(plan.root),let window=Desktop.attr(app,kAXFocusedWindowAttribute) else {return false}
        return CFEqual(window,plan.root)
    }
    private func checkField(_ item:AXUIElement) throws {
        let role=Desktop.attr(item,kAXRoleAttribute) as? String ?? ""
        guard [kAXTextAreaRole,kAXTextFieldRole].contains(role),
              Desktop.attr(item,kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              Desktop.attr(item,kAXEnabledAttribute) as? Bool != false else {throw Issue("只允许普通可编辑文本框。")}
    }
    private func range(_ item:AXUIElement) -> CFRange? {
        var r=CFRange()
        guard let v=Desktop.attr(item,kAXSelectedTextRangeAttribute),CFGetTypeID(v)==AXValueGetTypeID(),
              AXValueGetValue(v as! AXValue,.cfRange,&r) else {return nil}
        return r
    }
    private func fieldAtCursor(_ root:AXUIElement) throws -> AXUIElement {
        guard let item=focus(root) else {throw Issue("请先在所选窗口放置输入光标。")}
        try checkField(item)
        guard let selection=range(item),selection.length==0 else {throw Issue("为避免覆盖选区，请先放置光标。")}
        return item
    }
    typealias FrameConsent = @MainActor () async throws -> Double
    func prepare(_ op:Operation, in window:SCWindow, route:Route, key:String,
                 frameConsent:FrameConsent?=nil) async throws -> Prepared {
        dispatched=false
        try gate.guardDispatch()
        let root=try Desktop.root(window)
        let version=feed.revision
        try feed.check(version)
        var plan=Prepared(operation:op,window:window,root:root,frameVersion:version)
        switch op {
        case .activate,.navigate: break
        case .insert:
            let current=try fieldAtCursor(root)
            guard let rect=Desktop.rect(current),let caret=range(current) else {throw Issue("光标不可用。")}
            plan.field=Control(element:current,role:"",title:"",rect:rect)
            plan.caret=caret.location
        case .field(let label),.press(let label):
            let field:Bool
            if case .field=op {field=true} else {field=false}
            var candidate=try index.snapshot.find(label,field:field)
            // An incomplete or absent index gets one fresh, bounded lookup.
            if candidate==nil || index.snapshot.partial {
                plan.retries=1
                let box=window.frame
                let fresh=await Task.detached {ControlSnapshot.scan(root,frame:box)}.value
                try gate.guardDispatch()
                candidate=try fresh.find(label,field:field)
                if fresh.partial && candidate != nil {throw Issue("控件树不完整，无法确认目标唯一。")}
            }
            if let c=candidate {
                plan.position=c.point(window)
                if field {plan.field=c;break}
            } else {
                guard !field else {throw Issue("没有唯一输入框，请说出准确的控件名。")}
                if let focused=focus(root),Desktop.attr(focused,kAXSubroleAttribute) as? String==kAXSecureTextFieldSubrole {
                    throw Issue("密码输入期间不发送画面。")
                }
                if route == .deep,let frameConsent {
                    plan.consentMS=try await frameConsent()
                    try gate.guardDispatch()
                    try feed.check(version)
                    if let focused=focus(root),Desktop.attr(focused,kAXSubroleAttribute) as? String==kAXSecureTextFieldSubrole {
                        throw Issue("密码输入期间不发送画面。")
                    }
                }
                let t=now()
                let frame=try feed.snapshot(window)
                plan.capture=now()-t
                plan.path=route == .deep ? "视频帧" : "本地 OCR"
                if route == .deep {
                    (plan.position,plan.model,plan.usage)=try await DeepSeek.locate(frame,op.title,key)
                } else {
                    (plan.position,plan.model)=try await LocalOCR.locate(frame,op.title)
                }
                try gate.guardDispatch()
            }
            try feed.check(version)
            guard let point=plan.position else {throw Issue("没有落点。")}
            let b=try Desktop.resolve(window,point)
            if let candidate, !CFEqual(candidate.element,b.element) || candidate.title != b.title {throw Issue("按钮名称或位置已变化。")}
            plan.button=b
        }
        return plan
    }
    // No retries for a click, key, or write. Re-read state only.
    private func confirm(_ reason:String, timeout:Double=720,_ condition:()->Bool) async throws {
        let start=now()
        repeat {
            try gate.guardDispatch()
            if condition() {return}
            try await Task.sleep(for:.milliseconds(25))
        } while now()-start < timeout
        throw Issue("已发出操作，未确认"+reason+"，剩余步骤已停止。")
    }
    private func activate(_ p:Prepared) async throws {
        guard let pid=p.window.owningApplication?.processID,let target=NSRunningApplication(processIdentifier:pid) else {throw Issue("目标应用已退出。")}
        if !active(p) {
            try gate.guardDispatch()
            target.activate(options:[])
            try gate.guardDispatch()
            AXUIElementPerformAction(p.root,kAXRaiseAction as CFString)
        }
        try await confirm("窗口焦点") {active(p)}
    }
    private func requireOwner(_ item:AXUIElement,_ p:Prepared) throws {
        guard let parent=Desktop.attr(item,kAXWindowAttribute),CFEqual(parent,p.root) else {throw Issue("控件已离开所选窗口。")}
    }
    func execute(_ p:Prepared) async throws -> String {
        let w=p.window
        try gate.guardDispatch()
        guard let pid=w.owningApplication?.processID,
              let fresh=try await Desktop.windows().first(where:{$0.windowID==w.windowID && $0.owningApplication?.processID==pid}),
              fresh.frame==w.frame,CFEqual(try Desktop.root(fresh),p.root) else {throw Issue("目标窗口发生变化，请重新选择。")}
        try gate.guardDispatch()
        try feed.check(feed.revision)
        switch p.operation {
        case .activate:
            try await activate(p);dispatched=true
            return "焦点已确认"
        case .press:
            guard let target=p.button,let point=p.position else {throw Issue("没有可用按钮。")}
            try feed.check(p.frameVersion)
            let b=try Desktop.resolve(fresh,point)
            guard CFEqual(b.element,target.element),b.rect==target.rect,b.title==target.title else {throw Issue("按钮发生变化。")}
            try gate.guardDispatch()
            dispatched=true
            guard AXUIElementPerformAction(b.element,kAXPressAction as CFString) == .success else {throw Issue("目标应用未接受点击。")}
            try await confirm("画面变化"){feed.image != nil && feed.revision != p.frameVersion}
            return "按下后画面已变化"
        case .field:
            guard let field=p.field else {throw Issue("没有可用输入框。")}
            try requireOwner(field.element,p);try checkField(field.element)
            guard Desktop.rect(field.element)==field.rect else {throw Issue("输入框位置已变。")}
            try await activate(p)
            try gate.guardDispatch()
            dispatched=true
            guard AXUIElementSetAttributeValue(field.element,kAXFocusedAttribute as CFString,kCFBooleanTrue) == .success else {throw Issue("无法聚焦输入框。")}
            try await confirm("输入框焦点"){focus(p.root).map {CFEqual($0,field.element)} ?? false}
            return "输入框已聚焦"
        case .insert(let value):
            try await activate(p)
            let field=try fieldAtCursor(p.root)
            guard let prior=p.field,CFEqual(field,prior.element),let start=range(field)?.location,start==p.caret else {throw Issue("输入焦点或光标已变。")}
            // Some browsers acknowledge AXSelectedText without applying it.
            // AXValue is allowed only for a verified empty single-line field.
            let empty = start==0 && Desktop.attr(field,kAXRoleAttribute) as? String==kAXTextFieldRole &&
                Desktop.attr(field,kAXValueAttribute) as? String==""
            let attribute=(empty ? kAXValueAttribute : kAXSelectedTextAttribute) as CFString
            var settable:DarwinBoolean=false
            guard AXUIElementIsAttributeSettable(field,attribute,&settable) == .success,settable.boolValue else {throw Issue("应用不支持安全插入。")}
            if empty && Desktop.attr(field,kAXValueAttribute) as? String != "" {throw Issue("输入框已不为空。")}
            try gate.guardDispatch()
            dispatched=true
            guard AXUIElementSetAttributeValue(field,attribute,value as CFString) == .success else {throw Issue("未能插入文字。")}
            try await confirm("写入结果") {
                if empty {return Desktop.attr(field,kAXValueAttribute) as? String == value}
                return range(field)?.location==start+value.utf16.count
            }
            return empty ? "已验证输入值" : "已确认光标前移"
        case .navigate(let nav):
            try await activate(p)
            if let focused=focus(p.root),Desktop.attr(focused,kAXSubroleAttribute) as? String==kAXSecureTextFieldSubrole {throw Issue("密码输入期间不发送快捷键。")}
            let version=feed.revision, prior=focus(p.root)
            if [.tab,.backTab].contains(nav),let prior,Desktop.attr(prior,kAXRoleAttribute) as? String==kAXTextAreaRole {
                throw Issue("正文中 Tab 可能写入字符，已停止。")
            }
            guard let down=CGEvent(keyboardEventSource:nil,virtualKey:nav.key,keyDown:true),
                  let up=CGEvent(keyboardEventSource:nil,virtualKey:nav.key,keyDown:false) else {throw Issue("无法创建导航事件。")}
            let flags:CGEventFlags
            switch nav {
            case .all,.find:flags = .maskCommand
            case .backTab:flags = .maskShift
            case .tab:flags=[]
            default:flags = .maskSecondaryFn
            }
            down.flags=flags;up.flags=flags
            guard active(p) else {throw Issue("焦点已切换。")}
            try gate.guardDispatch()
            dispatched=true
            down.postToPid(pid); up.postToPid(pid)
            try await confirm("导航结果") {
                if let focused=focus(p.root) {
                    if nav == .all, let selection=range(focused),selection.length>0 {return true}
                    if [.find,.tab,.backTab].contains(nav),prior.map({!CFEqual($0,focused)}) ?? true {return true}
                }
                return feed.image != nil && feed.revision != version
            }
            return "导航后界面或焦点已变化"
        }
    }
}
