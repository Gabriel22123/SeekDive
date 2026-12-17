import AppKit

// Use Chrome's accessibility hierarchy. No Apple Events, injected JavaScript or clipboard.
@MainActor final class ChromeSearch {
    typealias Element=AXUIElement
    let site:SavedSite
    let gate:Takeover
    private(set) var browser:NSRunningApplication?
    private(set) var app:Element?
    private(set) var window:Element?

    init(_ site:SavedSite,gate:Takeover) {self.site=site;self.gate=gate}
    static func attr(_ e:Element,_ name:String) -> CFTypeRef? {
        var val:CFTypeRef?
        AXUIElementCopyAttributeValue(e,name as CFString,&val)
        return val
    }
    static func string(_ e:Element,_ name:String)->String {attr(e,name) as? String ?? ""}
    static func role(_ e:Element)->String {string(e,kAXRoleAttribute)}
    static func child(_ e:Element,_ name:String)->Element? {
        guard let value=attr(e,name),CFGetTypeID(value)==AXUIElementGetTypeID() else {return nil}
        return (value as! Element)
    }
    static func children(_ e:Element,_ limit:Int) -> [Element] {
        var values:CFArray?
        guard limit>0,AXUIElementCopyAttributeValues(e,kAXChildrenAttribute as CFString,0,limit,&values) == .success else {return []}
        return values as? [Element] ?? []
    }
    static func url(_ e:Element)->URL? {
        let raw=attr(e,kAXURLAttribute)
        if let u=raw as? URL {return u}
        if let s=raw as? String {return URL(string:s)}
        return nil
    }
    static func label(_ e:Element)->String {
        [kAXTitleAttribute,kAXDescriptionAttribute,kAXPlaceholderValueAttribute,kAXHelpAttribute].map{string(e,$0)}.filter{!$0.isEmpty}.joined(separator:" ")
    }
    func check() throws {
        try gate.guardDispatch()
        guard let browser,let app,!browser.isTerminated, browser.isActive else {throw Issue("Chrome 已失去焦点，已停止。")}
        if let window {
            guard let front=Self.child(app,kAXFocusedWindowAttribute),CFEqual(window,front) else {
                throw Issue("Chrome 窗口已切换。")
            }
        }
    }
    func attach(_ application:NSRunningApplication) throws {
        guard application.bundleIdentifier=="com.google.Chrome" else {throw Issue("请使用 Google Chrome。")}
        browser=application
        let ax=AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(ax,0.2)
        app=ax
    }
    func open() async throws {
        guard AXIsProcessTrusted() else {throw Issue("请先允许 SeekDive 使用辅助功能。")}
        guard let target=NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.google.Chrome"),SavedSite.accepts(site.url) else {throw Issue("Chrome 或安全书签不可用。")}
        let cfg=NSWorkspace.OpenConfiguration()
        cfg.activates=true
        try gate.guardDispatch()
        let running=try await NSWorkspace.shared.open([site.url],withApplicationAt:target,configuration:cfg)
        try attach(running)
        for _ in 0..<30 where !running.isActive {
            try gate.guardDispatch()
            try await Task.sleep(for:.milliseconds(80))
        }
        try check()
    }
    // Find the top-level web area in the focused Chrome window. Never descend into subframes.
    func web() throws -> Element? {
        try check()
        guard let app,let front=Self.child(app,kAXFocusedWindowAttribute) else {return nil}
        var nodes=[front]
        for i in 0..<300 {
            if i>=nodes.count {break}
            let e=nodes[i],role=Self.role(e)
            if role=="AXWebArea" {
                guard let url=Self.url(e),SavedSite.accepts(url),url.host?.lowercased()==site.host else {return nil}
                window=front
                return e
            }
            if ["AXToolbar","AXTabGroup","AXMenu","AXButton","AXStaticText","AXTextField"].contains(role) {continue}
            nodes += Self.children(e,300-nodes.count)
        }
        return nil
    }
    func page() async throws -> Element {
        let deadline=now()+12_000
        repeat {
            if let root=try web() {return root}
            try await Task.sleep(for:.milliseconds(200))
        } while now()<deadline
        throw Issue("没有找到书签站点的页面，请检查登录或网络。")
    }
}

extension ChromeSearch {
    struct Target {
        let element:Element
        let root:Element
        let role:String
        let label:String
        let url:URL
        let frame:CGRect?
        let row:AgentEvidence
    }
    struct View {
        var rows=[AgentEvidence]()
        var targets=[Int:Target]()
    }
    static func box(_ element:Element) -> CGRect? {
        var point=CGPoint.zero,size=CGSize.zero
        guard let p=attr(element,kAXPositionAttribute),let s=attr(element,kAXSizeAttribute),
              CFGetTypeID(p)==AXValueGetTypeID(),CFGetTypeID(s)==AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue,.cgPoint,&point),AXValueGetValue(s as! AXValue,.cgSize,&size),
              size.width>0,size.height>0 else {return nil}
        return CGRect(origin:point,size:size)
    }
    static let fields=["AXTextField","AXComboBox","AXTextArea","AXSearchField"]
    static let controls=fields+["AXButton","AXPopUpButton","AXLink","AXMenuButton","AXCheckBox","AXRadioButton","AXTab"]
    static func protected(_ e:Element)->Bool {
        string(e,kAXSubroleAttribute)==kAXSecureTextFieldSubrole || (attr(e,kAXEnabledAttribute) as? Bool)==false
    }
    func focused(_ e:Element) -> Bool {
        if let app,let current=Self.child(app,kAXFocusedUIElementAttribute) {return CFEqual(current,e)}
        return Self.attr(e,kAXFocusedAttribute) as? Bool == true
    }
    func observe(query:String?) async throws -> View {
        let root=try await page()
        guard let url=Self.url(root) else {throw Issue("无法确认页面来源。")}
        var view=View()
        let frame=Self.box(root) ?? window.flatMap(Self.box) ?? .zero
        let addr=url.absoluteString.removingPercentEncoding ?? ""
        let queryIn:(String)->Bool={value in query.map{value.localizedCaseInsensitiveContains($0)} ?? false}
        let busy=Self.attr(root,"AXBusy") as? Bool == true
        view.rows.append(AgentEvidence(id:0,role:"address",label:BrowserTask.mask(Self.label(root)),state:busy ? "加载中":"同站页面",hasQuery:queryIn(addr)))
        var q=[(root,0)],seen=0
        let maxNodes=1100
        let deadline=now()+2600
        var links=0
        while seen<q.count && now()<deadline {
            if seen%24==0 {
                try check()
                await Task.yield()
            }
            let (e,parent)=q[seen]
            seen+=1
            let r=Self.role(e)
            if r.isEmpty || (seen != 1 && r=="AXWebArea") {continue}
            if ["AXImage","AXScrollBar","AXSplitter"].contains(r) {continue}
            let field=Self.fields.contains(r)
            let control=Self.controls.contains(r)
            let item=control || r=="AXStaticText" || r=="AXHeading" || r=="AXDialog" || r=="AXGroup"
            if item && seen != 1 {
                let label=Self.label(e)
                if control && Self.protected(e) {
                    if Self.string(e,kAXSubroleAttribute)==kAXSecureTextFieldSubrole {throw Issue("检测到登录或密码界面，已停止。")}
                    continue
                }
                let value=(field || r=="AXStaticText") ? Self.string(e,kAXValueAttribute) : ""
                let clue=BrowserTask.mask(field ? label : label+" "+value)
                let echo=queryIn(value) || queryIn(label)
                if control || !clue.isEmpty || echo || r=="AXDialog" || r=="AXHeading" {
                    let rect=Self.box(e)
                    let visible=frame.isEmpty || rect.map{frame.intersects($0)} ?? true
                    if visible {
                        var location=""
                        if !frame.isEmpty,let rect {
                            location=String(Int((rect.midX-frame.minX)*100/frame.width))+"%,"+String(Int((rect.midY-frame.minY)*100/frame.height))+"%"
                        }
                        let state=field ? (value.isEmpty ? "空":"有值") : ""
                        let row=AgentEvidence(id:seen,role:r,label:clue,state:state,location:location,parent:parent,
                                              focused:field && focused(e),hasQuery:echo)
                        if r=="AXLink" {links+=1}
                        if (r != "AXLink" || links<=24 || echo || !clue.isEmpty) && (view.rows.count<96 || field || echo) {
                            view.rows.append(row)
                            if control || r=="AXGroup" || r=="AXStaticText" {
                                view.targets[seen]=Target(element:e,root:root,role:r,label:label,url:url,frame:rect,row:row)
                            }
                        }
                    }
                }
            }
            if r != "AXStaticText" && !field {
                let children=Self.children(e,maxNodes-q.count)
                q += children.map{($0,seen)}
            }
        }
        guard let current=try web(),CFEqual(current,root),Self.url(current)==url else {
            throw ObservationExpired()
        }
        return view
    }

    func validate(_ t:Target) throws {
        guard let root=try web() else {throw Issue("无法确认所选站点。")}
        guard CFEqual(t.root,root),Self.url(root)==t.url,
              Self.role(t.element)==t.role,!Self.protected(t.element),
              Self.label(t.element)==t.label,Self.box(t.element)==t.frame else {
            throw ObservationExpired()
        }
        var current:Element?=t.element
        for _ in 0..<60 {
            guard let e=current else {break}
            if CFEqual(e,root) {try check();return}
            current=Self.child(e,kAXParentAttribute)
        }
        throw Issue("无法确认控件所属页面。")
    }
    // Authorization boundary, not a target picker. Never substitute another control.
    static func searchControl(_ row:AgentEvidence) -> Bool {
        let label=row.label.lowercased()
        let unsafe=["删除","发送","分享","创建","提交订单","保存","清空","移除","退出","登录","密码","验证码","发布","delete","clear","send","password","sign in","log in"]
        guard !unsafe.contains(where:label.contains) else {return false}
        return ["搜索","检索","搜一搜","查找","search","find"].contains(where:label.contains)
    }
    func press(_ t:Target) throws {
        guard !["提交订单","授权登录","发送消息","立即购买","确认支付"].contains(where:t.label.contains),
              Self.searchControl(t.row),!["AXLink","AXRadioButton","AXCheckBox"].contains(t.role) else {throw Issue("只允许操作站内搜索控件。")}
        try validate(t)
        guard AXUIElementPerformAction(t.element,kAXPressAction as CFString) == .success else {throw Issue("该控件不接受辅助功能点击。")}
    }
    func type(_ text:String,into t:Target) async throws -> Bool {
        guard Self.fields.contains(t.role),Self.searchControl(t.row) || (t.row.focused && t.row.label.isEmpty && t.role != "AXTextArea"),
              Self.string(t.element,kAXValueAttribute).isEmpty else {throw Issue("模型选择的目标不是可用的空搜索框。")}
        try validate(t)
        if !focused(t.element) {
            guard AXUIElementSetAttributeValue(t.element,kAXFocusedAttribute as CFString,kCFBooleanTrue) == .success else {throw Issue("无法聚焦搜索框。")}
            // Focus can replace an element or change its geometry. Never reuse
            // the pre-focus snapshot to write, even when the frame looks unchanged.
            return false
        }
        guard focused(t.element),Self.attr(t.element,kAXValueAttribute) as? String == "" else {throw ObservationExpired()}
        try gate.guardDispatch()
        guard AXUIElementSetAttributeValue(t.element,kAXValueAttribute as CFString,text as CFString) == .success else {throw Issue("该输入框不支持写入。")}
        try await Task.sleep(for:.milliseconds(150))
        try check()
        guard Self.string(t.element,kAXValueAttribute)==text else {throw Issue("搜索词读回不匹配。")}
        return true
    }
    func submit(_ text:String,field:Element,target:Target) throws {
        try validate(target)
        guard let browser, CFEqual(field,target.element),focused(field),Self.string(field,kAXValueAttribute)==text,
              let down=CGEvent(keyboardEventSource:nil,virtualKey:36,keyDown:true),
              let up=CGEvent(keyboardEventSource:nil,virtualKey:36,keyDown:false) else {throw Issue("焦点或搜索词已变，未提交。")}
        down.flags=[];up.flags=[]
        try gate.guardDispatch()
        down.postToPid(browser.processIdentifier);up.postToPid(browser.processIdentifier)
    }
}
