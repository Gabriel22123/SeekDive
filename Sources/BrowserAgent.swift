import AppKit

// Only the model can propose a tool. The executor can return observations or
// reject an action. It never fills in a missing decision or changes the target.
@MainActor final class BrowserAgent {
    private let key:String
    private let gate:Takeover
    private var sites=[SavedSite]()
    private var chrome:ChromeSearch?
    private var view=ChromeSearch.View()
    private var field:AXUIElement?
    private var pendingFocus:AXUIElement?
    private var query:String?
    private var submitted=false
    private var plan:AgentDecision?
    private var posts=[PostEvidence]()
    private var answers=[AgentAnswer]()
    private var examined=[AgentAnswer]()
    private var scrolls=0
    private var reads=0
    private struct Rejected:Error {
        let feedback:String
        init(_ feedback:String) {self.feedback=feedback}
    }
    private var recoveries=0
    private var focusedOnly=false
    private var observation=AgentObservation()
    private var records=[AgentRecord]()
    private var history=[AgentDecision]()
    private var activeURL:URL?
    private var started=0.0
    private var command=""
    init(key:String,gate:Takeover) {self.key=key;self.gate=gate}

    func run(_ command:String,progress:@escaping (String)->Void) async throws -> BrowserReport {
        guard !command.isEmpty,command.utf16.count<=512,history.isEmpty else {throw Issue("请使用简短、单次的搜索任务。")}
        self.command=command
        started=now()
        var modelMS=0.0,prompt=0,completion=0,hasUsage=false
        do {
            for step in 1...22 {
                try gate.guardDispatch()
                if history.count>=3 && history.suffix(3).allSatisfy({$0.disposition=="rejected" && $0.action == history.last?.action && $0.action != .finish}) {
                    throw Issue("连续三次未获准执行同一操作，已停止请求。")
                }
                observation.submitted=submitted
                observation.reads=reads
                observation.scrolls=scrolls
                let begin=now()
                let (decision,reply)=try await AgentAPI.next(command,history:history,observation:observation,key:key)
                let returned=now()
                modelMS+=returned-begin
                try gate.guardDispatch()
                if let usage=reply.usage {
                    prompt+=usage.prompt_tokens;completion+=usage.completion_tokens;hasUsage=true
                }
                let action=decision.action.rawValue
                let previous=observation
                func span(_ text:String?) -> [Int]? {
                    guard let text,let range=command.range(of:text) else {return nil}
                    let ns=NSRange(range,in:command)
                    return [ns.location,ns.length]
                }
                let observed:[AgentEvidence]? = {
                    if decision.action == .open {return previous.bookmarks.filter{$0.id==decision.id}}
                    if decision.action == .finish {return previous.page.filter{decision.evidence?.contains($0.id)==true}}
                    if decision.id != nil {return previous.page.filter{$0.id==decision.id}}
                    return nil
                }()
                let target=decision.id.map{" #"+String($0)} ?? ""
                let model=String(reply.model.filter{$0.isLetter || $0.isNumber || "._-".contains($0)}.prefix(64))
                progress("第 \(step) 步 · DeepSeek → "+action+target)
                func record(_ feedback:String, _ disposition:String) {
                    records.append(AgentRecord(step:step,model:model,action:action,target:decision.id,source:"DeepSeek",
                        feedback:feedback,modelMS:Int(returned-begin),toolMS:Int(now()-returned),
                        inputTokens:reply.usage?.prompt_tokens,outputTokens:reply.usage?.completion_tokens,argumentSpan:span(decision.text),
                        observed:observed,disposition:disposition,siteSpan:span(decision.site),querySpan:span(decision.query),
                        cited:decision.action == .finish && disposition=="applied" ? decision.evidence:nil,
                        outcome:disposition=="applied" && [.plan,.finish].contains(decision.action) ? decision.outcome:nil,
                        postCount:[.read,.finish].contains(decision.action) ? posts.count:nil,
                        postIDs:decision.action == .read ? posts.map(\.id):nil))
                }
                var feedback:String
                focusedOnly=false
                do {
                    feedback=try await perform(decision)
                    try gate.guardDispatch()
                } catch let failure as Rejected {
                    try gate.guardDispatch()
                    history.append(AgentDecision(action:decision.action,id:decision.id,disposition:"rejected"))
                    record(failure.feedback,"rejected")
                    observation.status=failure.feedback
                    progress(failure.feedback)
                    continue
                } catch is ObservationExpired {
                    // No action was sent. Require a new model decision, never replay.
                    try gate.guardDispatch()
                    guard recoveries<3 else { throw Issue("页面连续变化，已达到重新观察上限。") }
                    recoveries+=1
                    feedback="目标已变化，未派发动作 · 已重新观察"
                    try await refresh(280)
                    try gate.guardDispatch()
                    var stale=AgentDecision(action:decision.action,id:decision.id)
                    stale.disposition="expired"
                    history.append(stale)
                    record(feedback,"expired")
                    observation.status=feedback
                    progress(feedback)
                    continue
                } catch {
                    record((error as? Issue)?.errorDescription ?? "blocked","blocked")
                    throw error
                }
                // Only validated, user-derived text can be included in a subsequent request.
                var accepted=AgentDecision(action:decision.action,id:decision.id)
                if decision.action == .bookmarks || decision.action == .type {accepted.text=decision.text}
                if decision.action == .plan,let plan {accepted=plan}
                accepted.disposition=focusedOnly ? "focusedOnly" : "applied"
                history.append(accepted)
                record(feedback,focusedOnly ? "focusedOnly":"applied")
                progress("第 \(step) 步 · "+feedback+" · \(Int(now()-begin)) ms")
                if decision.action == .finish {
                    return BrowserReport(summary:feedback,steps:step,totalMS:now()-started,modelMS:modelMS,model:model,
                        usage:hasUsage ? DeepSeek.Usage(prompt_tokens:prompt,completion_tokens:completion) : nil,answers:answers,examined:examined)
                }
                observation.status=feedback
            }
            throw Issue("达到 22 步上限，尚未获得完成证据。")
        } catch {
            throw error
        }
    }

    private func target(_ d:AgentDecision) throws -> ChromeSearch.Target {
        guard let id=d.id,let target=view.targets[id] else {throw Rejected("控件编号不在当前观察中，未操作。")}
        return target
    }
    private func refresh(_ ms:Int) async throws {
        try await Task.sleep(for:.milliseconds(ms))
        guard let chrome else {return}
        try gate.guardDispatch()
        let snapshot:ChromeSearch.View
        do {snapshot=try await chrome.observe(query:query)}
        catch is ObservationExpired {
            // A post-action observation raced with a new page. Retry the read only.
            try await Task.sleep(for:.milliseconds(350))
            try gate.guardDispatch()
            do {snapshot=try await chrome.observe(query:query)}
            catch is ObservationExpired {throw Issue("页面仍在切换，已停止后续动作。")}
        }
        guard let current=try chrome.web(), let url=ChromeSearch.url(current) else {throw Issue("书签站点已离开前台。")}
        if let previous=activeURL,previous != url {
            posts.removeAll()
            observation.posts=[]
            reads=0
        }
        activeURL=url
        view=snapshot
        observation.page=snapshot.rows
    }
    private func perform(_ d:AgentDecision) async throws -> String {
        try gate.guardDispatch()
        guard plan != nil || d.action == .plan || d.action == .stop else {throw Rejected("需先 plan 并分别给出 site、query、outcome。")}
        switch d.action {
        case .plan:
            guard plan==nil else {throw Rejected("计划已确定，禁止再次 plan。")}
            guard chrome==nil,let site=raw(d.site),let term=raw(d.query),let mode=d.outcome,
                  ["answer","search"].contains(mode) else {throw Rejected("计划须使用原话中的书签标题和检索词，并指定 answer 或 search。")}
            plan=AgentDecision(action:.plan,outcome:mode,site:site,query:term)
            sites=[]
            observation.bookmarks=[]
            return mode=="answer" ? "已区分书签、检索词和阅读目标" : "已区分书签与站内检索词"
        case .bookmarks:
            guard chrome==nil else {throw Rejected("已经打开一个站点。")}
            guard !history.contains(where:{$0.action == .bookmarks && $0.text==d.text && $0.disposition=="applied"}) else {throw Rejected("该片段已检索过，未再次检索。")}
            guard let term=raw(d.text) else {throw Rejected("书签检索词必须来自原话。")}
            let matches=try await Task.detached {try BookmarkStore.lookup(term)}.value
            try gate.guardDispatch()
            guard matches.count<=120 else {throw Issue("候选过多，请说出更完整的书签名称。")}
            sites=matches
            observation.bookmarks=BrowserTask.bookmarkRows(sites,term:term)
            if sites.isEmpty {return "书签标题匹配 0 项，允许更换原话片段重试。"}
            return "书签匹配 \(sites.count) 项"
        case .open:
            guard chrome==nil,let id=d.id,id>0,id<=sites.count else {throw Rejected("必须使用本轮实际匹配到的书签编号。")}
            let site=sites[id-1]
            let session=ChromeSearch(site,gate:gate)
            try await session.open()
            chrome=session
            observation.bookmarks=[]
            try await refresh(850)
            return "已从书签 #\(id) 打开并核对站点"
        case .press:
            guard let chrome,!submitted else {throw Issue("未授权点击。")}
            let t=try target(d)
            try chrome.press(t)
            if query != nil && t.role=="AXButton" {submitted=true}
            try await refresh(650)
            return "已激活控件并重新观察"
        case .type:
            guard let chrome,query==nil else {throw Issue("本次只允许输入一次。")}
            guard let text=raw(d.text),text==plan?.query else {throw Rejected("输入内容须为计划中原样的 query。")}
            let t=try target(d)
            guard ChromeSearch.searchControl(t.row) || pendingFocus.map({CFEqual($0,t.element)}) == true || history.contains(where:{$0.action == .press && $0.disposition=="applied"}) else {
                throw Issue("未确认输入框用于搜索。")
            }
            guard try await chrome.type(text,into:t) else {
                pendingFocus=t.element
                focusedOnly=true
                try await refresh(350)
                return "已请求聚焦，未写入 · 已重新观察"
            }
            pendingFocus=nil;query=text;field=t.element
            try await refresh(300)
            return "已输入并读回搜索词"
        case .submit:
            guard let chrome,let query,let field,!submitted else {throw Issue("未写入搜索词或已提交。")}
            try chrome.submit(query,field:field,target:target(d))
            submitted=true
            try await refresh(1150)
            return "已按回车并重新观察"
        case .wait:
            try await refresh(950)
            return "已等待并重新观察"
        case .read:
            guard reads<7 else {throw Issue("已达到 7 次阅读上限。")}
            guard submitted,plan?.outcome=="answer",let chrome,let query else {throw Rejected("仅能在提交站内检索后阅读结果。")}
            guard let root=try chrome.web(),ChromeSearch.url(root)==activeURL else {throw ObservationExpired()}
            let items=try await chrome.readPosts(query)
            try gate.guardDispatch()
            reads+=1
            let prior=posts.count
            for var item in items where posts.count<40 && item.signals.contains("[检索词]") {
                guard !posts.contains(where:{ old in
                    if let x=old.link,let y=item.link {return x==y}
                    return old.author==item.author && old.excerpt==item.excerpt
                }) else {continue}
                item.id=10001+posts.count
                posts.append(item)
            }
            observation.posts=posts.map(\.projection)
            return "本轮新增 \(posts.count-prior) 条，已读 \(posts.count) 条含检索词的帖子 · 最多 40 条"
        case .scroll:
            guard submitted,plan?.outcome=="answer",let chrome,scrolls<4 else {throw Rejected("仅允许搜索后向下滚动，最多 4 次。")}
            guard let root=try chrome.web(),ChromeSearch.url(root)==activeURL else {throw ObservationExpired()}
            try chrome.scrollPage()
            scrolls+=1
            try await refresh(550)
            return "已向下滚动 \(scrolls)/4 次，尚未读取新内容"
        case .finish:
            guard let chrome,let current=try chrome.web(),let activeURL else {throw Rejected("未确认结果页所属站点。")}
            guard ChromeSearch.url(current)==activeURL else {throw ObservationExpired()}
            if plan?.outcome=="answer" {
                if d.outcome != "empty" {return try answer(d)}
                guard posts.isEmpty,reads>0 else {throw Rejected("已有候选帖子或尚未阅读，不能报告空结果。")}
            }
            do {try BrowserTask.verify(d,rows:view.rows,submitted:submitted)}
            catch {throw Rejected("完成证据无效，需查询回显与独立结果证据。")}
            let ids=(d.evidence ?? []).map(String.init).joined(separator:",")
            let result=d.outcome=="empty" ? "明确空态" : "搜索结果"
            return "DeepSeek 已核对查询词与"+result+" · 证据 "+ids
        case .stop:
            throw Issue("DeepSeek 选择停止，未确认任务完成。")
        }
    }

    private func raw(_ value:String?) -> String? {
        try? BrowserTask.argument(AgentDecision(action:.plan,text:value),command:command)
    }
    private func answer(_ d:AgentDecision) throws -> String {
        guard submitted,reads>0,["matches","none"].contains(d.outcome ?? ""),
              let ids=d.evidence,!ids.isEmpty,Set(ids).count==ids.count,
              ids.allSatisfy({id in posts.contains{$0.id==id}}) else {
            throw Rejected("回答必须引用已阅读的 posts 编号，并给出 matches 或 none。")
        }
        let selected=posts.filter{ids.contains($0.id)}
        if d.outcome=="none" {
            guard selected.count==posts.count else {throw Rejected("报告未找到时须逐条核对并引用全部已读帖子。")}
            examined=selected.map { item in
                AgentAnswer(id:item.id,author:"未匹配 · #\(item.id)",excerpt:item.excerpt,link:item.link,location:item.location)
            }
            return "DeepSeek 在已读 \(selected.count) 条中未确认匹配 · 已核对 "+ids.map(String.init).joined(separator:"、")
        }
        answers=selected.map(\.answer)
        return "DeepSeek 在已读 \(posts.count) 条中找到 \(answers.count) 条符合条件的帖子"
    }
}
