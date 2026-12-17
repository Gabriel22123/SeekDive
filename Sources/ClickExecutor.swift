import AppKit
import ApplicationServices

// All decisions refer to a fresh local observation. No model-supplied coordinates.
enum ClickPolicy {
    enum Transport:Equatable {case ax,mouse,blocked}
    static func wheelDelta(_ text:String?)->Int32? {
        switch text {case "up":return 3;case "down":return -3;default:return nil}
    }
    static func transport(hasPress:Bool,pointer:Bool,visible:Bool)->Transport {
        if hasPress && !pointer {return .ax}
        return visible ? .mouse : .blocked
    }
    static func fallback(_ error:AXError,visible:Bool)->Bool {
        visible && (error == .actionUnsupported || error == .notImplemented)
    }
    static func retry(priorMouse:Bool,priorChanged:Bool,risky:Bool,pointer:Bool)->Bool {
        pointer && !priorMouse && !priorChanged && !risky
    }
    // Only custom, visible list captions without a semantic action host
    // prefer the physical event sequence. Never escalate an uncertain AXPress.
    static func customPointer(role:String,host:String?,inList:Bool,visible:Bool,risky:Bool)->Bool {
        !risky && visible && inList && role=="AXStaticText" &&
            (host==nil || host=="AXGroup" || host=="AXStaticText")
    }
    static func independentControl(_ role:String,pressable:Bool)->Bool {
        ["AXButton","AXLink","AXTextField","AXTextArea","AXWebArea","AXMenuItem","AXCheckBox",
         "AXRadioButton","AXSwitch","AXComboBox","AXOption","AXPopUpButton","AXMenuButton",
         "AXSlider","AXIncrementor","AXDisclosureTriangle"].contains(role) ||
            (pressable && !["AXStaticText","AXImage","AXHeading"].contains(role))
    }
    // Only the non-committing move precedes the suspension. The validated
    // press and release are posted in one uninterrupted operation.
    @MainActor static func pointerSequence(move:() throws -> Void,
            settle:() async throws -> Void, verify:() throws -> Void, commit:() throws -> Void) async throws {
        try Task.checkCancellation()
        try move()
        try await settle()
        try Task.checkCancellation()
        try verify()
        try Task.checkCancellation()
        try commit()
    }
    // The time budget can truncate either path. Only the common chain of
    // identified ancestors provides evidence that a surrounding control changed.
    static func ancestorsChanged<Node>(_ before:[(Node,Int)],_ after:[(Node,Int)],
                                       same:(Node,Node)->Bool)->Bool {
        for (old,new) in zip(before,after) {
            guard same(old.0,new.0) else {break}
            if old.1 != new.1 {return true}
        }
        return false
    }
}

// The rehearsal guard is injected for one task. It can veto but never choose
// an element, change the selected tool, or manufacture action parameters.
@MainActor protocol ClickGuard:AnyObject {
    func checkClick(pid:pid_t,target:AXUIElement,action:AXUIElement?,hit:AXUIElement?,label:String) throws
    func checkField(pid:pid_t,element:AXUIElement,label:String,value:String?) throws
}

@MainActor final class ClickExecutor {
    private let gate:Takeover
    private let guardrail:ClickGuard?
    private let record:(String)->Void
    private struct Dispatch {
        let pid:pid_t
        let window:AXUIElement?
        let label:String
        let point:CGPoint?
        let host:AXUIElement?
        let stamp:Double
        let mouse:Bool
        var changed:Bool
        let risky:Bool
    }
    private var last:Dispatch?
    private var pending=[Dispatch]()
    // Read by the serial toolbox only on a normal click return. A thrown
    // dispatch is tracked separately as a failed or interrupted step.
    var lastClickUnconfirmed:Bool { last?.changed == false }
    init(gate:Takeover,guardrail:ClickGuard?=nil,record:@escaping (String)->Void={_ in}) {
        self.gate=gate;self.guardrail=guardrail;self.record=record
    }
    func checkField(pid:pid_t,element:AXUIElement,label:String,value:String?) throws {
        try gate.guardDispatch()
        try guardrail?.checkField(pid:pid,element:element,label:label,value:value)
    }
    private func ref(_ item:AXUIElement,_ key:String) -> AXUIElement? {
        guard let a=Desktop.attr(item,key),CFGetTypeID(a)==AXUIElementGetTypeID() else {return nil}
        return (a as! AXUIElement)
    }
    private func same(_ a:AXUIElement?,_ b:AXUIElement?)->Bool {
        guard let a,let b else {return a==nil && b==nil}
        return CFEqual(a,b)
    }
    private func belongs(_ e:AXUIElement,_ pid:pid_t)->Bool {
        var owner:pid_t=0
        return AXUIElementGetPid(e,&owner) == .success && owner==pid
    }
    private func safe(_ e:AXUIElement) throws {
        let sub=Desktop.attr(e,kAXSubroleAttribute) as? String ?? ""
        guard !sub.contains("Secure"),Desktop.attr(e,kAXRoleAttribute) as? String != "AXSecureTextField",
              Desktop.attr(e,"AXProtectedContent") as? Bool != true,Desktop.attr(e,"AXHidden") as? Bool != true,
              Desktop.attr(e,kAXEnabledAttribute) as? Bool != false
        else {throw Issue("受保护、隐藏或禁用的控件，未点击。")}
    }
    // A missing AXWindow is common on embedded text. Only a chain of parents
    // owned by the same process ending at the original window is equivalent.
    // A conflicting window, a PID change or a missing parent always vetoes.
    static func isInWindow(_ element:AXUIElement,window:AXUIElement,pid:pid_t)->Bool {
        var node=element
        for _ in 0..<40 {
            var owner:pid_t=0
            guard AXUIElementGetPid(node,&owner) == .success,owner==pid else {return false}
            if CFEqual(node,window) {return true}
            if let direct=Desktop.attr(node,kAXWindowAttribute) {return CFEqual(direct,window)}
            guard Desktop.attr(node,kAXRoleAttribute) as? String != kAXWindowRole,
                  let parent=Desktop.attr(node,kAXParentAttribute),
                  CFGetTypeID(parent)==AXUIElementGetTypeID() else {return false}
            node=parent as! AXUIElement
        }
        return false
    }

    func element(at point:CGPoint,pid:pid_t,window:AXUIElement) throws -> AXUIElement {
        try gate.guardDispatch()
        guard let bounds=Desktop.rect(window),bounds.contains(point) else {
            record("out_of_bounds")
            throw Issue("落点超出当前窗口，请重新观察。")
        }
        var candidate:AXUIElement?
        let status=AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(point.x),Float(point.y),&candidate)
        guard status == .success,let first=candidate else {
            record("hit_unavailable")
            throw Issue("系统未返回落点控件，请重新观察。")
        }
        guard belongs(first,pid) else {
            record("foreign_process")
            throw Issue("其他应用遮挡了落点，未点击。")
        }
        guard Self.isInWindow(first,window:window,pid:pid) else {
            record("foreign_window")
            throw Issue("无法确认落点属于原窗口，请检查弹出窗口。")
        }
        try safe(first)
        return first
    }

    static func probePoints(center:CGPoint,visible:CGRect?)->[CGPoint] {
        guard let visible,visible.contains(center),visible.width.isFinite,visible.height.isFinite else {return [center]}
        var points=[center]
        if visible.width>=8 {
            points += [-0.30,0.30].map{CGPoint(x:visible.midX+$0*visible.width,y:center.y)}
        }
        if visible.height>=8 {
            points += [-0.30,0.30].map{CGPoint(x:center.x,y:visible.midY+$0*visible.height)}
        }
        return points
    }
    private func hit(_ point:CGPoint,pid:pid_t,window:AXUIElement,target:AXUIElement,action:AXUIElement?) throws -> AXUIElement? {
        let first=try element(at:point,pid:pid,window:window)
        // The hit test may return the wrapper that paints a static label.
        // Accept only the exact immediate parent with one matching child.
        if Desktop.attr(target,kAXRoleAttribute) as? String == "AXStaticText",
           same(first,ref(target,kAXParentAttribute)),
           let role=Desktop.attr(first,kAXRoleAttribute) as? String,
           ["AXGroup","AXListItem","AXOption","AXCell"].contains(role),
           let bounds=Desktop.rect(first),let label=Desktop.rect(target),
           bounds.contains(point),label.contains(point),
           MacControls.canHostLabel(role:"AXGroup",host:bounds,label:label),
           let children=Desktop.attr(first,kAXChildrenAttribute) as? [AXUIElement],
           children.count==1,same(children.first,target) {
            return first
        }
        var candidate:AXUIElement?=first
        // An overlaid sibling is never an acceptable hit. A label, its actual
        // action host, or a leaf inside the exact button is acceptable.
        for _ in 0..<7 {
            guard let item=candidate,belongs(item,pid),!same(item,window) else {break}
            try safe(item)
            if same(item,target) || same(item,action) {
                guard let rect=Desktop.rect(item),rect.contains(point) else {break}
                return first
            }
            let role=Desktop.attr(item,kAXRoleAttribute) as? String ?? ""
            var names:CFArray?
            let pressable=AXUIElementCopyActionNames(item,&names) == .success &&
                ((names as? [String])?.contains(kAXPressAction as String) == true)
            if ClickPolicy.independentControl(role,pressable:pressable) {break}
            candidate=ref(item,kAXParentAttribute)
        }
        return nil
    }

    // Capture a small, local-only state fingerprint. A focus change alone is
    // useful feedback but never proof of a successful submission.
    private struct Stamp {
        let front:pid_t?
        let window:AXUIElement?
        let focus:AXUIElement?
        let target:Int
        let around:[(AXUIElement,Int)]
    }
    private func digest(_ element:AXUIElement) -> Int {
        var h=Hasher()
        let role=Desktop.attr(element,kAXRoleAttribute) as? String ?? ""
        h.combine(role)
        let keys=["AXTitle","AXSelected","AXExpanded","AXEnabled","AXValueDescription"] +
            (["AXButton","AXCheckBox","AXStaticText","AXRadioButton","AXPopUpButton"].contains(role) ? ["AXValue"]:[])
        var result:CFArray?
        if AXUIElementCopyMultipleAttributeValues(element,keys as CFArray,[],&result) == .success,
           let values=result as? [Any] {
            for a in values {
                if let s=a as? String {h.combine(String(s.prefix(120)))}
                else if let n=a as? NSNumber {h.combine(n.stringValue)}
            }
        }
        var n=0
        if AXUIElementGetAttributeValueCount(element,kAXChildrenAttribute as CFString,&n) == .success {h.combine(n)}
        return h.finalize()
    }
    private func sample(_ target:AXUIElement,_ app:AXUIElement)->Stamp {
        let win=ref(app,kAXFocusedWindowAttribute),focus=ref(app,kAXFocusedUIElementAttribute)
        var around=[(AXUIElement,Int)](),cursor=ref(target,kAXParentAttribute)
        let end=now()+110
        for _ in 0..<10 {
            guard let p=cursor,now()<end else {break}
            around.append((p,digest(p)))
            if same(p,win) {break}
            cursor=ref(p,kAXParentAttribute)
        }
        return Stamp(front:NSWorkspace.shared.frontmostApplication?.processIdentifier,window:win,focus:focus,
                     target:digest(target),around:around)
    }
    private func change(_ before:Stamp,_ after:Stamp)->String? {
        if before.front != after.front || !same(before.window,after.window) {return "前台窗口变化"}
        if before.target != after.target {return "目标状态变化"}
        if ClickPolicy.ancestorsChanged(before.around,after.around,same:{CFEqual($0,$1)}) {return "周边控件变化"}
        return nil
    }
    private func remember(_ dispatch:Dispatch) {
        if let previous=last,!previous.changed || previous.risky {
            pending.append(previous)
            if pending.count>16 {pending.removeFirst()}
        }
        last=dispatch
    }
    private func repeated(pid:pid_t,window:AXUIElement?,label:String,point:CGPoint?,host:AXUIElement?,
                          pointer:Bool,risky:Bool) throws {
        func matches(_ item:Dispatch)->Bool {
            guard item.pid==pid,same(window,item.window) else {return false}
            if let host,let prior=item.host,same(host,prior) {return true}
            guard item.label==label else {return false}
            if let a=item.point,let b=point {return hypot(a.x-b.x,a.y-b.y)<=6}
            return true
        }
        guard let last=([last].compactMap{$0}+pending.reversed()).first(where:matches) else {return}
        let age=now()-last.stamp
        if !risky && !last.risky && last.changed && age>1000 {return}
        if age>15_000 && !risky && !last.risky {return}
        guard ClickPolicy.retry(priorMouse:last.mouse,priorChanged:last.changed,risky:risky || last.risky,pointer:pointer)
        else {
            if !pointer && !last.mouse && !last.changed && !risky && !last.risky {
                throw Issue("已对同一目标执行过 AXPress。先观察核对。仅当普通导航明确无效，可在新观察中用 pointer。")
            }
            throw Issue("同一目标已经收到过操作请求，本次未重复派发。请核对关联控件和剩余选择。")
        }
    }

    // A process can own several overlapping windows. AppKit needs the receiving
    // window number as well as the Quartz location to route a PID-directed click.
    static func windowPoint(_ point:CGPoint,in bounds:CGRect)->CGPoint {
        CGPoint(x:point.x-bounds.minX,y:point.y-bounds.minY)
    }
    // A plain CG scroll event has no AppKit destination window. Seed the
    // window metadata in memory, then copy one vertical line-wheel impulse.
    // The carrier is never posted. Verify the converted event before use.
    static func wheelEvent(delta:Int32,location:NSPoint,windowNumber:Int) throws -> CGEvent {
        guard delta==3 || delta == -3,windowNumber>0,location.x.isFinite,location.y.isFinite,
              let wheel=CGEvent(scrollWheelEvent2Source:nil,units:.line,wheelCount:1,wheel1:delta,wheel2:0,wheel3:0),
              let e=NSEvent.mouseEvent(with:.mouseMoved,location:location,modifierFlags:[],
                    timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:windowNumber,context:nil,
                    eventNumber:0,clickCount:0,pressure:0)?.cgEvent else {throw Issue("无法生成定向滚动事件。")}
        e.type = .scrollWheel
        let axes:[CGEventField]=[.scrollWheelEventDeltaAxis1,.scrollWheelEventDeltaAxis2,.scrollWheelEventDeltaAxis3,
            .scrollWheelEventFixedPtDeltaAxis1,.scrollWheelEventFixedPtDeltaAxis2,.scrollWheelEventFixedPtDeltaAxis3,
            .scrollWheelEventPointDeltaAxis1,.scrollWheelEventPointDeltaAxis2,.scrollWheelEventPointDeltaAxis3]
        for field in axes {e.setIntegerValueField(field,value:wheel.getIntegerValueField(field))}
        guard axes.allSatisfy({e.getIntegerValueField($0)==wheel.getIntegerValueField($0)}),
              let received=NSEvent(cgEvent:e),received.type == .scrollWheel,received.windowNumber==windowNumber,
              received.scrollingDeltaX==0,received.scrollingDeltaY==CGFloat(delta),
              !received.hasPreciseScrollingDeltas,received.phase.isEmpty,received.momentumPhase.isEmpty
        else {throw Issue("无法核实定向滚动事件。")}
        return e
    }
    private enum Delivery {case hover,click,wheel(Int32)}
    private func sendMouse(pid:pid_t,window:AXUIElement,expectedID:CGWindowID?,point:CGPoint,delivery:Delivery) throws -> CGWindowID {
        let screenPoint=NSPoint(x:point.x,y:CGDisplayBounds(CGMainDisplayID()).height-point.y)
        func topWindow()->Int { NSWindow.windowNumber(at:screenPoint,belowWindowWithWindowNumber:0) }
        let number=topWindow()
        guard number>0,let id=CGWindowID(exactly:number),expectedID==nil || id==expectedID,
              let infos=CGWindowListCopyWindowInfo(.optionIncludingWindow,id) as? [[String:Any]],infos.count==1,
              let info=infos.first,info[kCGWindowOwnerPID as String] as? pid_t == pid,
              info[kCGWindowNumber as String] as? CGWindowID == id,
              let raw=info[kCGWindowBounds as String] as? NSDictionary,
              let bounds=CGRect(dictionaryRepresentation:raw),bounds.contains(point),
              let ax=Desktop.rect(window),ax.contains(point),
              abs(bounds.minX-ax.minX)<=1,abs(bounds.minY-ax.minY)<=1,
              abs(bounds.maxX-ax.maxX)<=1,abs(bounds.maxY-ax.maxY)<=1 else {
            record("window_mismatch")
            throw Issue("落点窗口与原窗口不一致，未派发。请重新观察。")
        }
        let sequence=Int.random(in:1...Int(Int16.max))
        // postToPid bypasses the normal WindowServer coordinate conversion.
        // These CoreGraphics symbols are not public SDK API. Fail closed on
        // unsupported systems, never fall back to a global HID click.
        typealias SetPoint = @convention(c) (CGEvent,CGPoint)->Void
        typealias GetPoint = @convention(c) (CGEvent)->CGPoint
        let defaultHandle=UnsafeMutableRawPointer(bitPattern:-2) // Darwin RTLD_DEFAULT
        guard let setter=dlsym(defaultHandle,"CGEventSetWindowLocation"),
              let getter=dlsym(defaultHandle,"CGEventGetWindowLocation") else {
            throw Issue("本机不能设置定向事件的窗口内坐标，未派发。")
        }
        let setPoint=unsafeBitCast(setter,to:SetPoint.self)
        let getPoint=unsafeBitCast(getter,to:GetPoint.self)
        let offset=Self.windowPoint(point,in:bounds)
        let location=NSPoint(x:offset.x,y:bounds.height-offset.y)
        func event(_ type:NSEvent.EventType) throws -> CGEvent {
            guard let e=NSEvent.mouseEvent(with:type,location:location,modifierFlags:[],
                     timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:number,context:nil,
                     eventNumber:sequence,clickCount:type == .mouseMoved ? 0:1,pressure:type == .leftMouseDown ? 1:0)?.cgEvent else {
                throw Issue("无法生成点击事件。")
            }
            e.setIntegerValueField(.mouseEventWindowUnderMousePointer,value:Int64(id))
            e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,value:Int64(id))
            return e
        }
        let events:[CGEvent]
        switch delivery {
        case .hover:events=[try event(.mouseMoved)]
        case .click:events=[try event(.leftMouseDown),try event(.leftMouseUp)]
        case .wheel(let delta):events=[try Self.wheelEvent(delta:delta,location:location,windowNumber:number)]
        }
        for e in events {
            e.location=point
            setPoint(e,offset)
            e.setIntegerValueField(.eventTargetUnixProcessID,value:Int64(pid))
            guard getPoint(e)==offset,e.location==point,e.getIntegerValueField(.eventTargetUnixProcessID)==Int64(pid),
                  let current=NSEvent(cgEvent:e),current.windowNumber==number else {
                throw Issue("无法核实定向事件的窗口与坐标，未派发。")
            }
            if case .wheel(let delta)=delivery {
                guard current.type == .scrollWheel,current.scrollingDeltaX==0,current.scrollingDeltaY==CGFloat(delta)
                else {throw Issue("滚动方向或事件类型不符，未派发。")}
            }
        }
        guard topWindow()==number,Desktop.rect(window)==ax,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid
        else {throw Issue("落点窗口已切换或移动，未派发。")}
        try gate.guardDispatch()
        for event in events {event.postToPid(pid)}
        return id
    }
    // The centre can hit another element at the edge of a clipped row.
    // Only probe inside the same visible item. A foreign window, protected
    // element or failed hit test throws immediately. Never try a different row.
    static func wheelAnchor<T>(in visible:CGRect,probe:(CGPoint) throws -> T?) rethrows -> (CGPoint,T)? {
        guard !visible.isNull,!visible.isInfinite,!visible.isEmpty else {return nil}
        let center=CGPoint(x:visible.midX,y:visible.midY)
        for point in probePoints(center:center,visible:visible) where visible.contains(point) {
            if let recipient=try probe(point) {return (point,recipient)}
        }
        return nil
    }
    func scrollItem(pid:pid_t,window:AXUIElement,target:AXUIElement,visible:CGRect,label:String,
                    delta:Int32,revalidate:(CGPoint) throws -> Void) throws -> String {
        try gate.guardDispatch()
        guard !label.isEmpty,!MacControls.sensitive(label),!MacControls.consequential(label)
        else {throw Issue("不能在这个列表项上操作。")}
        guard let (point,first)=try Self.wheelAnchor(in:visible,probe:{ candidate in
            try hit(candidate,pid:pid,window:window,target:target,action:nil)
        }) else {
            record("wheel_hit_mismatch")
            throw Issue("滚动落点与列表项不一致，未派发。请重新观察，在同一列中选择另一个完整可见的列表项作为滚动位置。")
        }
        if point != CGPoint(x:visible.midX,y:visible.midY) {record("wheel_offset")}
        try guardrail?.checkClick(pid:pid,target:target,action:nil,hit:first,label:label)
        try revalidate(point)
        guard let fresh=try hit(point,pid:pid,window:window,target:target,action:nil),same(first,fresh)
        else {throw Issue("滚动目标已变化，未派发。")}
        _=try sendMouse(pid:pid,window:window,expectedID:nil,point:point,delivery:.wheel(delta))
        record("wheel_sent")
        return "已向列表位置派发一次滚轮事件，尚未核实是否滚动。请重新 observe 核对可见项和原字段。"
    }
    func click(pid:pid_t,window:AXUIElement?,expectedID:CGWindowID?=nil,target:AXUIElement,action:AXUIElement?,frame:CGRect?,point:CGPoint?,
               label:String,pointer:Bool,risky:Bool,custom:Bool=false,
               afterHover:() async throws -> Void = {},revalidate:() throws -> Void) async throws -> String {
        let app=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.15)
        let sensitive=MacControls.sensitive(label)
        guard !sensitive else {throw Issue("含敏感内容的目标不开放。")}
        let risk=risky || MacControls.consequential(label)
        let visible=window != nil && point.map{frame?.contains($0)==true}==true
        let route=ClickPolicy.transport(hasPress:action != nil,pointer:pointer || (custom && !risk),visible:visible)
        guard route != .blocked else {throw Issue("当前目标没有可验证的可见落点，请重新观察或滚动。")}
        var destination=point
        var pinnedLeaf:AXUIElement?
        func validate(_ mouse:Bool) throws {
            try gate.guardDispatch()
            try revalidate()
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier==pid,belongs(target,pid),
                  window==nil || same(window,ref(app,kAXFocusedWindowAttribute)) else {throw Issue("前台应用或窗口已切换，未派发。")}
            try safe(target)
            if let action {
                guard belongs(action,pid) else {throw Issue("操作对象已切换。")}
                try safe(action)
            }
            if let focus=ref(app,kAXFocusedUIElementAttribute) {try safe(focus)}
            var first:AXUIElement?
            if mouse {
                guard visible,let window,let point else {throw Issue("当前目标没有可核实的落点。")}
                // Probe only the same visible AX rectangle. OCR coordinates
                // are fixed; another window, PID or protected hit aborts.
                let region=expectedID==nil && !risk ? frame:nil
                let candidates=pinnedLeaf == nil ? Self.probePoints(center:point,visible:region):[destination ?? point]
                for candidate in candidates {
                    if let leaf=try hit(candidate,pid:pid,window:window,target:target,action:action) {
                        if let pinnedLeaf {
                            guard same(leaf,pinnedLeaf) else {
                                record("hover_changed_hit")
                                throw Issue("悬停后命中对象发生变化，未按下鼠标。请重新观察。")
                            }
                        } else if candidate != point {
                            try revalidate()
                            guard let fresh=try hit(candidate,pid:pid,window:window,target:target,action:action),
                                  same(fresh,leaf) else {throw Issue("落点已变化，请重新观察。")}
                            record("verified_offset")
                        }
                        destination=candidate
                        first=leaf
                        pinnedLeaf=leaf
                        break
                    }
                }
                guard first != nil else {
                    record("different_element")
                    throw Issue("目标被其他控件遮住或位置不一致，未点击。请重新核对当前画面和可见选项。")
                }
            }
            // AXPress addresses a validated object directly. Only a mouse
            // event has a hit recipient. Revalidate on any fallback.
            try guardrail?.checkClick(pid:pid,target:target,action:mouse ? nil:action,hit:first,label:label)
            try gate.guardDispatch()
        }
        try gate.guardDispatch()
        try repeated(pid:pid,window:window,label:label,point:point,host:action,pointer:pointer,risky:risk)
        var before=sample(action ?? target,app)
        await Task.yield()
        var mouse=route == .mouse
        try validate(mouse)
        if !mouse,let action {
            let error=AXUIElementPerformAction(action,kAXPressAction as CFString)
            if error != .success {
                // Only unimplemented actions prove that no input was sent.
                guard ClickPolicy.fallback(error,visible:visible) else {
                    remember(Dispatch(pid:pid,window:window,label:label,point:point,host:action,stamp:now(),mouse:false,changed:false,risky:true))
                    record("ax_unknown")
                    throw Issue("AX 请求结果不确定（\(error.rawValue)）。重新观察，不要重放可能已生效的操作。")
                }
                mouse=true
                await Task.yield()
                try validate(true)
            }
        }
        if mouse {
            guard let point=destination,let window else {throw Issue("缺少可验证的窗口或落点。")}
            try repeated(pid:pid,window:window,label:label,point:point,host:action,pointer:pointer,risky:risk)
            var pinnedID:CGWindowID?
            try await ClickPolicy.pointerSequence(move:{
                pinnedID=try sendMouse(pid:pid,window:window,expectedID:expectedID,point:point,delivery:.hover)
                record("hover_sent")
            },settle:{
                try await Task.sleep(for:.milliseconds(110))
                try gate.guardDispatch()
                try await afterHover()
            },verify:{
                try gate.guardDispatch()
                before=sample(action ?? target,app)
                try validate(true)
                record("hover_verified")
            },commit:{
                guard let pinnedID else {throw Issue("未确认悬停窗口，未点击。")}
                _=try sendMouse(pid:pid,window:window,expectedID:pinnedID,point:point,delivery:.click)
            })
        }
        // Store before the first suspension, including when the next utterance
        // cancels the postcondition check.
        remember(Dispatch(pid:pid,window:window,label:label,point:mouse ? destination:point,host:action,stamp:now(),mouse:mouse,changed:false,risky:risk))
        record(mouse ? "mouse_sent":"ax_sent")
        let method=mouse ? "鼠标点击":"AXPress"
        var focusChanged=false
        for delay in [110,210,360] {
            try await Task.sleep(for:.milliseconds(delay))
            try gate.guardDispatch()
            let after=sample(action ?? target,app)
            if let reason=change(before,after) {
                last?.changed=true
                record("changed")
                return "\(method) 已派发，检测到\(reason)。请重新观察实际结果，不能据此判断提交成功。"
            }
            focusChanged=focusChanged || !same(before.focus,after.focus)
        }
        record(focusChanged ? "focus_only":"no_change")
        let detail=focusChanged ? "只有焦点变化":"未检测到控件变化"
        let hint=risk || mouse ? "请核对实际状态，不要重复派发。" : "重新观察。仅当普通导航明确未生效时，可用 pointer 或 screen_pointer 点击新的编号。"
        return "\(method) 已派发，\(detail)。"+hint
    }
}
