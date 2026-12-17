import AppKit
import ScreenCaptureKit
import Vision
import ApplicationServices

let labels = ["音乐","天气","照片","计时","日历","地图"]
private let glyphs = ["music.note","cloud.sun.fill","photo.fill","timer","calendar","map.fill"]
private let inks: [NSColor] = [.systemPink,.systemBlue,.systemPurple,.systemOrange,.systemTeal,.systemGreen]

final class Tile: NSButton {
    var kind = 0
    var selected = false
    override func draw(_ dirtyRect: NSRect) {
        let accent=inks[kind]
        let path = NSBezierPath(roundedRect:bounds.insetBy(dx:1,dy:1),xRadius:17,yRadius:17)
        (selected ? accent.withAlphaComponent(0.12) : NSColor.controlBackgroundColor).setFill()
        path.fill()
        (selected ? accent : NSColor.separatorColor.withAlphaComponent(0.19)).setStroke()
        path.lineWidth = selected ? 2.5 : 1
        path.stroke()
        func text(_ title:String, _ font:NSFont, _ color:NSColor, _ x:CGFloat?, _ y:CGFloat) {
            let a: [NSAttributedString.Key:Any] = [.font:font,.foregroundColor:color]
            let w = (title as NSString).size(withAttributes:a).width
            (title as NSString).draw(at:NSPoint(x:x ?? (bounds.width-w)*0.5,y:y),withAttributes:a)
        }
        text(String(tag),.monospacedDigitSystemFont(ofSize:15,weight:.semibold),.secondaryLabelColor,14,12)
        let center=NSPoint(x:bounds.midX,y:bounds.midY-17)
        let circle=NSRect(x:center.x-25,y:center.y-25,width:50,height:50)
        accent.withAlphaComponent(0.12).setFill()
        NSBezierPath(ovalIn:circle).fill()
        let config = NSImage.SymbolConfiguration(pointSize:22,weight:.medium).applying(.init(paletteColors:[accent]))
        if let icon=NSImage(systemSymbolName:glyphs[kind],accessibilityDescription:nil)?.withSymbolConfiguration(config) {
            icon.draw(in:NSRect(x:center.x-icon.size.width/2,y:center.y-icon.size.height/2,width:icon.size.width,height:icon.size.height))
        }
        text(labels[kind],.systemFont(ofSize:21,weight:.semibold),.labelColor,nil,bounds.midY+17)
        if selected { text("✓",.boldSystemFont(ofSize:17),accent,bounds.width-28,10) }
    }
}

final class Board: NSView {
    private var tiles=[Tile]()
    private(set) var revision=0
    private(set) var interactions=0
    func matches(_ ids:[Int],steps:[String]) -> Bool {
        guard ids.count==steps.count else {return false}
        return zip(ids,steps).allSatisfy {id,step in
            (1...tiles.count).contains(id) && tiles[id-1].title==Spoken.label(step)
        }
    }
    private(set) var selected: String?
    var onPick: ((String)->Void)?
    override var isFlipped: Bool { true }
    override init(frame:NSRect) {
        super.init(frame:frame)
        for i in 0..<6 {
            let t=Tile()
            t.isBordered=false; t.tag=i+1; t.target=self; t.action = #selector(pick(_:))
            tiles.append(t); addSubview(t)
        }
        shuffle()
    }
    required init?(coder:NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        let w=bounds.width/3,h=bounds.height/2
        for (i,t) in tiles.enumerated() {
            t.frame=NSRect(x:CGFloat(i%3)*w,y:CGFloat(i/3)*h,width:w,height:h).insetBy(dx:6,dy:6).integral
        }
    }
    func shuffle() {
        revision += 1
        selected=nil
        var layout=labels.indices.shuffled()
        if layout==tiles.map(\.kind) {layout.swapAt(0,1)}
        for (t,k) in zip(tiles,layout) {
            t.kind=k; t.title=labels[k]; t.selected=false; t.needsDisplay=true
        }
    }
    @objc private func pick(_ item: Tile) {
        interactions+=1
        selected=item.title
        for t in tiles { t.selected = t===item; t.needsDisplay=true }
        onPick?(item.title)
    }
    func press(_ id:Int) throws -> String {
        guard (1...tiles.count).contains(id) else { throw Issue("按钮不存在。") }
        let tile=tiles[id-1]
        selected=nil
        guard tile.sendAction(tile.action,to:tile.target), let selected else { throw Issue("按钮没有响应。") }
        return selected
    }
    func observe() throws -> Observation {
        layoutSubtreeIfNeeded()
        guard bounds.width>100, let rep=bitmapImageRepForCachingDisplay(in:bounds) else { throw Issue("练习板还没有显示。") }
        cacheDisplay(in:bounds,to:rep)
        guard let data=rep.representation(using:.png,properties:[:]) else { throw Issue("截图编码失败。") }
        return Observation(png:data,demo:true)
    }
    static func expected(_ command:String) -> String? {
        let matches=labels.filter {command.contains($0)}
        return matches.count==1 ? matches[0] : nil
    }
}
enum LocalOCR {
    private static func recognize(_ image:Observation,smallText:Bool) throws -> [VNRecognizedTextObservation] {
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages=["zh-Hans","en-US"]
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection=false
        if smallText {request.minimumTextHeight=0.006}
        if image.demo { request.customWords=labels }
        try VNImageRequestHandler(data:image.png,options:[:]).perform([request])
        try Task.checkCancellation()
        return request.results ?? []
    }
    static func words(_ image:Observation) async throws -> [(String,CGRect)] {
        try recognize(image,smallText:false).compactMap { ob in
            guard let name=ob.topCandidates(1).first?.string.replacingOccurrences(of:" ",with:""),
                  !name.isEmpty else { return nil }
            return (name,ob.boundingBox)
        }
    }

    struct Region {
        let text:String
        let box:CGRect
        // Check sensitive data against the whole line before exposing cells.
        let source:String
        var actionable=true
    }

    // A single Vision observation can span adjacent cells. Only split a
    // numeric sequence when Vision supplies disjoint boxes for every token.
    // Falling back to equal subdivisions can click a gap or a different cell.
    static func regions(_ line:String,box:CGRect,locate:(Range<String.Index>) -> CGRect?) -> [Region] {
        let text=line.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty else {return []}
        let tokens=line.split(whereSeparator:{$0.isWhitespace || $0=="|" || $0=="｜"})
        guard tokens.count>1,tokens.allSatisfy({
            $0.range(of:#"\A[0-9０-９]{1,4}(?:[:：][0-9０-９]{1,2})?\z"#,options:.regularExpression) != nil
        }) else {return [Region(text:text,box:box,source:text)]}
        var cells=[Region]()
        for token in tokens {
            guard let rect=locate(token.startIndex..<token.endIndex),
                  rect.width>0,rect.height>0,CGRect(x:0,y:0,width:1,height:1).contains(rect),
                  box.contains(CGPoint(x:rect.midX,y:rect.midY)),
                  cells.last.map({$0.box.maxX<=rect.minX}) ?? true
            else {
                return [Region(text:text,box:box,source:text,actionable:false)]
            }
            cells.append(Region(text:String(token),box:rect,source:text))
        }
        return cells
    }

    static func regions(_ image:Observation) async throws -> [Region] {
        try recognize(image,smallText:true).flatMap { observation -> [Region] in
            guard let candidate=observation.topCandidates(1).first else {return []}
            return regions(candidate.string,box:observation.boundingBox) { range in
                try? candidate.boundingBox(for:range)?.boundingBox
            }
        }
    }

    // Rows follow the visual order on screen. The column is a within-row
    // ordinal, so labels of different widths need not share a fixed grid.
    static func rows(_ regions:[Region]) -> [[Region]] {
        let sorted=regions.sorted{$0.box.midY>$1.box.midY}
        var rows=[[Region]]()
        for region in sorted {
            if let first=rows.last?.first?.box,
               first.midY-region.box.midY<=min(first.height,region.box.height)*0.5 {
                rows[rows.count-1].append(region)
            } else {
                rows.append([region])
            }
        }
        return rows.map{$0.sorted{$0.box.midX<$1.box.midX}}
    }
    static func readBoard(_ image:Observation) async throws -> [String] {
        var order=Array(repeating:"",count:6)
        for (fragment,box) in try await words(image) {
            let matches=labels.filter(fragment.contains)
            guard matches.count==1,let word=matches.first else { continue }
            let index=Int(box.midX*3)+3*Int((1-box.midY)*2)
            if order.indices.contains(index) {
                guard order[index].isEmpty || order[index]==word else { throw Issue("按钮文字存在歧义，请重试。") }
                order[index]=word
            }
        }
        return order
    }
    static func locate(_ image:Observation, _ command:String) async throws -> (Decision,String) {
        let hits=try await words(image).filter { command.contains($0.0) && !$0.0.allSatisfy(\.isNumber) }.map(\.1)
        guard hits.count==1,let box=hits.first else { throw Issue("本地 OCR 没有匹配到唯一按钮，请说出完整按钮名称。") }
        let id = 1+Int(box.midX*3)+3*Int((1-box.midY)*2)
        let result=Decision(action:"click",target:id,x:Int(box.midX*1000),y:Int((1-box.midY)*1000))
        try result.validate(demo:image.demo)
        return (result,"Apple Vision")
    }
}

@MainActor enum Desktop {
    static func windows() async throws -> [SCWindow] {
        guard CGPreflightScreenCaptureAccess() else {
            throw Issue("未开启屏幕录制。可先读取控件，或在设置中手动授权。")
        }
        let list = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
        return list.windows.filter { w in
            guard let app=w.owningApplication else { return false }
            if let own=Bundle.main.bundleIdentifier,app.bundleIdentifier==own {return false}
            return app.processID != ProcessInfo.processInfo.processIdentifier && w.windowLayer==0 &&
                w.frame.width>140 && w.frame.height>90 && !app.applicationName.isEmpty
        }
    }
    // Never send an AX tree to the model. Only inspect standard buttons in the selected window.
    struct Button {
        let element: AXUIElement
        let title: String
        let rect: CGRect
        func point(in window:SCWindow) -> Decision {
            Decision(action:"click",target:nil,
                x:Int(1000*(rect.midX-window.frame.minX)/window.frame.width),
                y:Int(1000*(rect.midY-window.frame.minY)/window.frame.height))
        }
    }
    nonisolated static func attr(_ obj:AXUIElement,_ name:String) -> CFTypeRef? {
        var value:CFTypeRef?
        AXUIElementCopyAttributeValue(obj,name as CFString,&value)
        return value
    }
    nonisolated static func rect(_ item:AXUIElement) -> CGRect? {
        var p=CGPoint.zero, s=CGSize.zero
        guard let pos=attr(item,kAXPositionAttribute),let size=attr(item,kAXSizeAttribute),
              CFGetTypeID(pos)==AXValueGetTypeID(),CFGetTypeID(size)==AXValueGetTypeID(),
              AXValueGetValue(pos as! AXValue,.cgPoint,&p),AXValueGetValue(size as! AXValue,.cgSize,&s),
              s.width>0,s.height>0 else {return nil}
        return CGRect(origin:p,size:s)
    }
    static func root(_ w:SCWindow) throws -> AXUIElement {
        guard let pid=w.owningApplication?.processID, AXIsProcessTrusted()
        else {throw Issue("请先在系统设置中为 SeekDive 启用辅助功能权限。")}
        let app=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.25)
        let matches=(attr(app,kAXWindowsAttribute) as? [AXUIElement] ?? []).filter {
            guard let r=rect($0) else {return false}
            return abs(r.minX-w.frame.minX)<=2 && abs(r.maxX-w.frame.maxX)<=2 &&
                abs(r.minY-w.frame.minY)<=2 && abs(r.maxY-w.frame.maxY)<=2
        }
        guard matches.count==1 else {throw Issue("无法唯一确认窗口，请重新选择。")}
        return matches[0]
    }
    static func button(_ item: AXUIElement, _ w:SCWindow) -> Button? {
        guard attr(item,kAXRoleAttribute) as? String == kAXButtonRole,
              attr(item,kAXEnabledAttribute) as? Bool != false,
              let r=rect(item),w.frame.contains(CGPoint(x:r.midX,y:r.midY)) else {return nil}
        let name=[kAXTitleAttribute,kAXDescriptionAttribute].compactMap{attr(item,$0) as? String}.first{!$0.isEmpty} ?? ""
        return Button(element:item,title:name,rect:r)
    }
    static func unique(_ w:SCWindow,command:String) throws -> Button? {
        let title=Spoken.label(command)
        let window=try root(w)
        var queue=[window], seen=0, match:Button?
        let deadline=now()+100
        while let item=queue.popLast() {
            try Task.checkCancellation()
            seen+=1
            if seen>180 || now()>deadline {return nil}
            if let candidate=button(item,w) {
                if candidate.title==title {
                    guard match==nil else {return nil}
                    match=candidate
                }
                continue
            }
            if let children=attr(item,kAXChildrenAttribute) as? [AXUIElement] {queue.append(contentsOf:children)}
        }
        return match
    }
    static func resolve(_ w:SCWindow,_ decision:Decision) throws -> Button {
        try decision.validate(demo:false)
        let window=try root(w)
        guard let pid=w.owningApplication?.processID,let x=decision.x,let y=decision.y else {throw Issue("窗口不可用。")}
        let px=w.frame.minX+w.frame.width*Double(x)/1000,py=w.frame.minY+w.frame.height*Double(y)/1000
        var element:AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid),Float(px),Float(py),&element) == .success
        else {throw Issue("落点没有可访问的控件。")}
        // Chromium can return the static text inside a button. Walk only
        // ancestors of the hit element, never nearby or underlying controls.
        for _ in 0..<5 {
            guard let item=element, !CFEqual(item,window) else {break}
            if let target=button(item,w),target.rect.contains(CGPoint(x:px,y:py)),
               let owner=attr(item,kAXWindowAttribute),CFEqual(owner,window) {return target}
            guard let parent=attr(item,kAXParentAttribute),CFGetTypeID(parent)==AXUIElementGetTypeID() else {break}
            element=(parent as! AXUIElement)
        }
        throw Issue("目标不是所选窗口的标准按钮，未执行。")
    }
    static func press(_ w:SCWindow, target:Button, decision:Decision, feed:WindowFeed, version:UInt64) async throws {
        let current=try await windows()
        try Task.checkCancellation()
        guard current.contains(where:{$0.windowID==w.windowID && $0.owningApplication?.processID==w.owningApplication?.processID && $0.frame==w.frame})
        else {throw Issue("目标窗口已移动或关闭。")}
        try feed.check(version)
        let fresh=try resolve(w,decision)
        guard CFEqual(fresh.element,target.element), fresh.rect==target.rect, fresh.title==target.title
        else {throw Issue("目标按钮已改变。")}
        try Task.checkCancellation()
        guard AXUIElementPerformAction(fresh.element,kAXPressAction as CFString) == .success else {throw Issue("应用不支持按钮点击。")}
    }
}
