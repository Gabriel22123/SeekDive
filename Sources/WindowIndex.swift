import AppKit
import ScreenCaptureKit

struct Control {
    let element:AXUIElement
    let role:String
    let title:String
    let rect:CGRect
    var isField:Bool {role==kAXTextFieldRole || role==kAXTextAreaRole}
    var key:String {role+"|"+title+"|"+NSStringFromRect(rect.integral)}
    func point(_ w:SCWindow) -> Decision {
        let box=w.frame.intersection(rect)
        return Decision(action:"click",target:nil,x:Int((box.midX-w.frame.minX)*1000/w.frame.width),y:Int((box.midY-w.frame.minY)*1000/w.frame.height))
    }
}

struct ControlSnapshot {
    var controls=[Control]()
    var partial=false
    var seen=0
    static func scan(_ root:AXUIElement,frame:CGRect) -> ControlSnapshot {
        var result=ControlSnapshot()
        var queue=[root]
        let until=now()+240
        while result.seen < queue.count {
            if result.seen>=400 || now()>until || Task.isCancelled {result.partial=true;break}
            let item=queue[result.seen];result.seen+=1
            guard let role=Desktop.attr(item,kAXRoleAttribute) as? String else {continue}
            if [kAXButtonRole,kAXTextFieldRole,kAXTextAreaRole].contains(role) {
                guard Desktop.attr(item,kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                      Desktop.attr(item,kAXEnabledAttribute) as? Bool != false,
                      let rect=Desktop.rect(item), rect.intersects(frame),rect.width>=8,rect.height>=8 else {continue}
                let name=[kAXTitleAttribute,kAXDescriptionAttribute,kAXPlaceholderValueAttribute]
                    .lazy.compactMap{Desktop.attr(item,$0) as? String}.first{!$0.isEmpty} ?? (role==kAXTextAreaRole ? "正文" : "")
                guard !name.isEmpty else {continue}
                result.controls.append(Control(element:item,role:role,title:String(name.prefix(120)),rect:rect))
            } else if ![kAXStaticTextRole,kAXImageRole,kAXScrollBarRole,kAXMenuRole].contains(role) {
                var children:CFArray?
                if AXUIElementCopyAttributeValues(item,kAXChildrenAttribute as CFString,0,401,&children) == .success,
                   let nodes=children as? [AXUIElement] {queue.append(contentsOf:nodes.prefix(max(0,401-queue.count)))}
            }
        }
        return result
    }
    func find(_ label:String,field:Bool) throws -> Control? {
        let matches=controls.filter{$0.isField==field && Spoken.clean($0.title)==label}
        guard matches.count<=1 else {throw Issue("同名控件不唯一，未执行。")}
        return matches.first
    }
}

@MainActor final class WindowIndex:ObservableObject {
    @Published private(set) var count=0
    @Published private(set) var delta=0
    @Published private(set) var revision=0
    @Published private(set) var limited=false
    private(set) var snapshot=ControlSnapshot()
    var badge:String {
        let suffix=limited ? " 部分" : ""
        return "AX \(count) 项 · Δ\(delta)\(suffix)"
    }
    deinit {loop?.cancel();worker?.cancel()}
    private var loop:Task<Void,Never>?
    private var worker:Task<ControlSnapshot,Never>?
    private var epoch=UUID()
    private var keys=Set<String>()
    func stop() {
        epoch=UUID();loop?.cancel();worker?.cancel();loop=nil;worker=nil
        snapshot=ControlSnapshot();keys=[]; count=0;delta=0;revision=0;limited=false
    }
    func attach(_ window:SCWindow) {
        stop()
        let id=epoch
        loop=Task { [weak self] in
            while !Task.isCancelled {
                if AXIsProcessTrusted(),let root=try? Desktop.root(window) {
                    let frame=window.frame
                    let work=Task.detached(priority:.utility) {ControlSnapshot.scan(root,frame:frame)}
                    self?.worker=work
                    let next=await work.value
                    guard let self,self.epoch==id,!Task.isCancelled else {return}
                    let updated=Set(next.controls.map(\.key))
                    self.snapshot=next
                    if updated != self.keys || self.revision==0 || self.count != next.controls.count {
                        self.delta=self.keys.symmetricDifference(updated).count
                        self.keys=updated;self.revision+=1;self.count=next.controls.count
                    }
                    if self.limited != next.partial {self.limited=next.partial}
                } else if let self,self.epoch==id,self.count>0 {
                    self.snapshot=ControlSnapshot();self.keys=[];self.count=0;self.revision+=1
                }
                try? await Task.sleep(for:.milliseconds(420))
            }
        }
    }
}
