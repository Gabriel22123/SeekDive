import AppKit

// Local-only representation. No inference of buying, selling or relevance is made here.
struct PostNode {
    var role:String
    var hint:String=""
    var text:String=""
    var link:URL?
    var children=[Int]()
}

enum PostReader {
    // Chrome can flatten each result into adjacent headline, byline, date and
    // counters. Join only repeated, unambiguous pairs within the same parent.
    // Never walk past an intervening row or use a user's profile URL as a post.
    private static func bindBylines(_ input:[PostNode],host:String) -> [PostNode] {
        var tree=input
        func subnodes(_ i:Int) -> [Int] { [i]+input[i].children.flatMap(subnodes) }
        func isProfile(_ i:Int) -> Bool {
            let path=input[i].link?.path.lowercased() ?? ""
            return path.range(of:#"(^|/)(?:users?|member|people|profile|person|author|u)(?:/|$|[-_])"#,options:.regularExpression) != nil
        }
        for (parent,list) in input.enumerated() where list.children.count>=4 {
            var bylines=[Int:Int]()
            let siblings=list.children
            for (title,info) in zip(siblings,siblings.dropFirst()) {
                let headline=input[title],byline=input[info]
                guard headline.role=="AXLink",let link=headline.link,!isProfile(title),
                      ReadingEvidence.safeLink(link,host:host) != nil,
                      !headline.text.isEmpty || !headline.children.isEmpty,
                      ["AXGroup","AXLink"].contains(byline.role) else {continue}
                let ids=subnodes(info)
                let anchors=ids.filter{input[$0].role=="AXLink"}
                guard anchors.count==1,let profile=anchors.first,isProfile(profile) else {continue}
                let named=subnodes(profile).filter {
                    input[$0].hint.range(of:#"name|nick|author|publisher"#,options:.regularExpression) != nil
                }
                guard !named.isEmpty else {continue}
                let leaves=Set(named.flatMap(subnodes).filter{input[$0].role=="AXStaticText" && !input[$0].text.isEmpty})
                guard leaves.count==1,let leaf=leaves.first else {continue}
                bylines[title]=leaf
            }
            guard bylines.count>=2 else {continue}
            var leading=[Int](),skip=false
            for id in siblings {
                if skip {skip=false;continue}
                guard let name=bylines[id] else {leading.append(id);continue}
                let display=tree.count
                tree.append(PostNode(role:"AXStaticText",hint:"author",text:input[name].text))
                leading.append(tree.count)
                tree.append(PostNode(role:"AXArticle",hint:"paired",children:[id,display]))
                skip=true
            }
            tree[parent].children=leading
        }
        return tree
    }
    static func collect(_ source:[PostNode],query:String,host:String) -> [PostEvidence] {
        let tree=bindBylines(source,host:host)
        guard !tree.isEmpty,!query.isEmpty else {return []}
        let grouped=["AXGroup","AXListItem","AXArticle","AXRow","AXLink","AXCell","AXGenericContainer"]
        func profile(_ n:PostNode) -> Bool {
            let path=n.link?.path.lowercased().split(separator:"/") ?? []
            return path.contains(where:{["user","users","member","people","profile","person","author","u"].contains($0)})
        }
        func author(_ n:PostNode) -> Bool {
            n.hint.range(of:#"author|nickname|user[-_ ]?name|user[-_ ]?nick|nick[-_ ]?name|poster[-_ ]?name|owner|display[-_ ]?name|avatar|publisher"#,options:.regularExpression) != nil || profile(n)
        }
        func timestamp(_ n:PostNode) -> Bool {
            n.hint.contains("time") || n.text.range(of:#"^(?:发布于\s*)?(?:刚刚|昨天|今天|前天|\d+\s*(?:分钟|小时|天|秒)前|\d{1,4}[-/.年]\d{1,2}[-/.月]\d{1,2}|\d{1,2}[-/月]\d{1,2}(?:日|\s|$)|\d\d?:\d\d)"#,options:.regularExpression) != nil
        }
        func container(_ n:PostNode) -> Bool {
            ["AXListItem","AXArticle","AXRow"].contains(n.role) ||
            n.hint.range(of:#"article|listitem|(?:^|[-_\s])(card|item|post|entry|result|thread)(?:$|[-_\s])"#,options:.regularExpression) != nil
        }
        func cleanName(_ source:String) -> String? {
            let name=source.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !name.isEmpty,name.count<=36,
                  !name.localizedCaseInsensitiveContains(query),
                  !name.contains("@"),!name.contains("://"),!name.contains("…"),
                  name.range(of:#"\d{7,}|\s{2,}|[。!?！？\n]"#,options:.regularExpression)==nil,
                  ReadingEvidence.excerpt(name,query:"")==name else {return nil}
            return name
        }
        var parents=Array(repeating:-1,count:tree.count)
        var groups=Set<Int>()
        for (i,n) in tree.enumerated() {
            for child in n.children {parents[child]=i}
            let peers=n.children.filter { grouped.contains(tree[$0].role) && !tree[$0].children.isEmpty }
            for j in peers where peers.count>=2 {
                let item=tree[j]
                let similar=peers.contains { k in
                    let other=tree[k]
                    return k != j && other.role==item.role && (other.hint==item.hint ||
                        (!other.children.isEmpty && other.children.count==item.children.count &&
                        tree[other.children[0]].role==tree[item.children[0]].role))
                }
                if similar { groups.insert(j) }
            }
            if container(n) || (n.role=="AXLink" && n.link != nil && !n.children.isEmpty) {groups.insert(i)}
        }
        func descendants(_ i:Int) -> [Int] {
            [i]+tree[i].children.flatMap(descendants)
        }
        func visibleText(_ i:Int) -> [Int] {
            let ids=tree[i].children.flatMap(visibleText)
            if !ids.isEmpty {return ids}
            return tree[i].text.isEmpty ? [] : [i]
        }
        func hit(_ i:Int) -> Bool {tree[i].text.localizedCaseInsensitiveContains(query)}
        var results=[PostEvidence](),used=Set<Int>()
        for leaf in visibleText(0) where hit(leaf) {
            var i=leaf
            while i>0 {
                defer {i=parents[i]}
                guard groups.contains(i),!used.contains(i) else {
                    if used.contains(i) {break}
                    continue
                }
                let ids=descendants(i)
                let texts=visibleText(i)
                guard ids.count<=150,texts.count<=55, !texts.isEmpty else {continue}
                let marked=ids.filter{author(tree[$0])}
                let names=Set(marked.flatMap(visibleText).compactMap {cleanName(tree[$0].text)})
                let dates=texts.filter{timestamp(tree[$0])}
                let links=ids.compactMap { j -> URL? in
                    let n=tree[j]
                    guard let url=n.link,!author(n),!profile(n),
                          (visibleText(j).contains(where:hit) || timestamp(n) ||
                           url.path.range(of:#"(?i)/(?:posts?|thread|detail|article|entry|note|status|topic)/"#,options:.regularExpression) != nil)
                    else {return nil}
                    return ReadingEvidence.safeLink(url,host:host)
                }
                // A repeated inline highlight, navigation row or suggestion isn't a post.
                let structural=container(tree[i]) && texts.count>=2
                // Prefer the containing card over a nested linked headline.
                if names.isEmpty && dates.isEmpty && parents[i]>0 {
                    let outer=parents[i]
                    if tree[outer].children.contains(where:{ child in
                        child != i && !groups.contains(child) && descendants(child).contains(where:{author(tree[$0]) || timestamp(tree[$0])})
                    }) {
                        groups.insert(outer)
                        continue
                    }
                }
                guard !names.isEmpty || !dates.isEmpty || !links.isEmpty || structural else {continue}
                // Reject a common ancestor containing multiple authors or separate result cards.
                let subcards=tree[i].children.filter { j in
                    groups.contains(j) && descendants(j).contains(where:{author(tree[$0]) || timestamp(tree[$0])})
                }
                guard subcards.count<2,names.count<=1 else {break}
                var excluded=Set(marked.flatMap(visibleText)+dates)
                var display=names.first ?? ""
                if display.isEmpty,let date=dates.first,let pos=texts.firstIndex(of:date),pos>0,
                   let first=texts.prefix(pos).last,let name=cleanName(tree[first].text),
                   (parents[first]==parents[date] && (pos==1 || tree[parents[first]].children.count<=3)) ||
                   tree[parents[first]].hint.contains("header") {
                    display=name
                    excluded.insert(first)
                }
                let raw=texts.filter{!excluded.contains($0)}.map{tree[$0].text}.joined(separator:" ")
                let signals=ReadingEvidence.mask(raw,query:query)
                guard signals.contains("[检索词]") else {continue}
                let excerpt=ReadingEvidence.excerpt(raw,query:query)
                let link=Set(links).count==1 ? links.first:nil
                let peers=tree[parents[i]].children.filter{tree[i].hint=="paired" ? tree[$0].hint=="paired" : groups.contains($0)}
                let position=tree[i].hint=="paired" ? "同组已绑定条目 \((peers.firstIndex(of:i) ?? results.count)+1)" : "已读片段 \(results.count+1)"
                results.append(PostEvidence(id:10001+results.count,signals:signals,author:display,excerpt:excerpt,link:link,location:position))
                used.insert(i)
                break
            }
            if results.count>=40 {break}
        }
        return results
    }
}

extension ChromeSearch {
    func readPosts(_ query:String) async throws -> [PostEvidence] {
        guard let root=try web(),let origin=Self.url(root) else {throw ObservationExpired()}
        let deadline=now()+6000
        let budget=2200
        var elements=[root],tree=[PostNode](),cursor=0
        let attrs=[kAXRoleAttribute,kAXSubroleAttribute,"AXDOMClassList",kAXTitleAttribute,kAXDescriptionAttribute,kAXURLAttribute] as CFArray
        while cursor<elements.count && now()<deadline {
            if cursor%24==0 {try check();await Task.yield()}
            let e=elements[cursor]
            var values:CFArray?
            let ok=AXUIElementCopyMultipleAttributeValues(e,attrs,[],&values)
            let fields=values as? [AnyObject] ?? []
            let batched=ok == .success && fields.count==6
            let role=batched ? fields[0] as? String ?? Self.role(e) : Self.role(e)
            let sub=batched ? fields[1] as? String ?? "" : Self.string(e,kAXSubroleAttribute)
            guard sub != kAXSecureTextFieldSubrole else {throw Issue("检测到密码界面，已停止。")}
            var n=PostNode(role:role)
            defer {tree.append(n);cursor+=1}
            if role.isEmpty || (cursor>0 && role=="AXWebArea") || Self.fields.contains(role) ||
                ["AXMenu","AXListBox","AXDialog","AXButton","AXToolbar","AXScrollBar","AXTabGroup","AXCheckBox","AXImage"].contains(role) {continue}
            let classes=batched ? fields[2] as? [String] : Self.attr(e,"AXDOMClassList") as? [String]
            n.hint=([sub]+(classes ?? [])).joined(separator:" ").lowercased()
            if role=="AXLink" {n.link=batched ? fields[5] as? URL ?? Self.url(e) : Self.url(e)}
            if ["AXStaticText","AXLink","AXHeading"].contains(role) {
                var text=batched ? fields[3] as? String ?? "" : Self.label(e)
                if text.isEmpty && role=="AXStaticText" {text=Self.string(e,kAXValueAttribute)}
                if text.isEmpty && batched {text=fields[4] as? String ?? ""}
                n.text=String(text.prefix(2400)).trimmingCharacters(in:.whitespacesAndNewlines)
            }
            if role != "AXStaticText" {
                let next=Self.children(e,budget-elements.count)
                n.children=Array(elements.count..<(elements.count+next.count))
                elements+=next
            }
        }
        guard let current=try web(),CFEqual(current,root),Self.url(current)==origin else {throw ObservationExpired()}
        let end=tree.count
        for i in tree.indices {tree[i].children.removeAll{$0>=end}}
        let items=PostReader.collect(tree,query:query,host:site.host)
        try check()
        return items
    }

    func scrollPage() throws {
        guard let root=try web(),let app,let browser,let focus=Self.child(app,kAXFocusedUIElementAttribute) else {throw ObservationExpired()}
        var current:Element?=focus
        for _ in 0..<60 {
            guard let e=current else {break}
            if CFEqual(e,root) {
                if AXUIElementPerformAction(root,"AXScrollDownByPage" as CFString) == .success {return}
                guard let down=CGEvent(keyboardEventSource:nil,virtualKey:121,keyDown:true),
                      let up=CGEvent(keyboardEventSource:nil,virtualKey:121,keyDown:false) else {break}
                down.flags=[];up.flags=[]
                try check()
                down.postToPid(browser.processIdentifier);up.postToPid(browser.processIdentifier)
                return
            }
            if ["AXDialog","AXMenu","AXListBox","AXTextArea"].contains(Self.role(e)) || Self.protected(e) {break}
            current=Self.child(e,kAXParentAttribute)
        }
        throw Issue("未确认滚动目标是站内结果页，已停止。")
    }
}
