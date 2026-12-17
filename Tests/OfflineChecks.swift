import Foundation

// A synthetic reader. All observations, model replies and input events stay in memory.
@MainActor private final class Reader: AssistantToolbox {
    let environment = "test"
    let looping: Bool
    var reads = 0
    var closed = false

    init(looping: Bool) { self.looping = looping }

    func perform(_ call: AssistantCall) async throws -> AssistantToolResult {
        precondition(call.action == "observe")
        reads += 1
        let page = looping ? reads % 2 : reads
        return AssistantToolResult("#\(reads) AXStaticText Page \(page) g\(reads).1 @310,210 可点")
    }

    func close() { closed = true }
}

@main @MainActor struct OfflineChecks {
    static func checkVoicePauses() {
        func makePhrase(_ text:String, voicedMS:Double=800) -> VoiceBoundary {
            var b=VoiceBoundary()
            precondition(b.feed(rms:0.04,ms:voicedMS) == .begin)
            b.updatePreview(text)
            return b
        }
        func expectSilence(_ b:inout VoiceBoundary, frames:Int) {
            for _ in 1..<frames {precondition(b.feed(rms:0,ms:40) == .append)}
            precondition(b.feed(rms:0,ms:40) == .finish)
        }
        var short=makePhrase("现在几点了")
        expectSilence(&short,frames:11)
        // An old decoder may still publish a final preview after the endpoint.
        short.updatePreview("上一句的结果")
        precondition(short.feed(rms:0.04,ms:100) == .begin)
        expectSilence(&short,frames:20)
        var long=makePhrase("读一下最新的文章",voicedMS:3200)
        expectSilence(&long,frames:15)
        for text in ["","停止","停止。","先找到文件然后","先查一下，","请把它改成"] {
            var b=makePhrase(text)
            expectSilence(&b,frames:20)
        }
        var revised=makePhrase("查一下")
        for _ in 0..<10 {precondition(revised.feed(rms:0,ms:40) == .append)}
        revised.updatePreview("查一下天气")
        precondition(revised.feed(rms:0,ms:40) == .append)
        revised.updatePreview("查一下天气")
        precondition(revised.feed(rms:0,ms:40) == .append)
        precondition(revised.feed(rms:0,ms:40) == .finish)
        var resumed=makePhrase("打开文件夹")
        for _ in 0..<10 {precondition(resumed.feed(rms:0,ms:40) == .append)}
        precondition(resumed.feed(rms:0.1,ms:40) == .append)
        expectSilence(&resumed,frames:11)
        print("OK adaptive pauses, revisions, incomplete phrases, late previews and resumed speech")
    }

    static func main() async throws {
        checkVoicePauses()
        checkPicker()
        checkListHistory()
        try checkCompletionAfterList()
        try checkPrivacy()
        try await checkMemoryRevocation()
        try await checkAmendment()
        try await checkDuplicateReads()
        try checkWindowHints()
        try await windowCycle()
        try await checkProgress(looping: false)
        try await checkProgress(looping: true)
    }

    // A shape and finish picker uses one AX group for two visible columns.
    // The first click changes the available options but leaves the field open.
    static func checkPicker() {
        let observe = AssistantCall(action: "observe")
        let before = AssistantStep(call: observe, result: "#8 AXStaticText 圆形 g2.1 @310,230 可点 新出现", failed: false)
        let click = AssistantCall(action: "press", id: 8)
        let target = AssistantAPI.historicalTarget(click, in: [before])
        let pending = AssistantStep(call: click, result: "已派发", failed: false, target: target, unconfirmedClick: true)
        let rows = [
            "#21 AXStaticText 哑光 g6.3 @580,230 可点 组仍可见",
            "#22 AXButton 矩形 g4.1 @160,100 可按",
            "#23 AXStaticText 圆形 g6.1 @310,230 可点 上次点按 组仍可见",
            "#24 AXStaticText 亮光 g6.4 @580,360 可点 组仍可见",
            "#25 AXStaticText 矩形 g6.2 @310,360 可点 组仍可见"
        ]
        let after = AssistantStep(call: observe, result: rows.joined(separator: "\n"), failed: false)
        let input = AssistantContext(task: "圆形哑光", updates: [], recent: [], environment: "test",
                                     steps: [before, pending, after])
        let steps = AssistantAPI.currentContext(input).steps
        precondition(steps.count == 3 && steps[1].call.id == nil)
        precondition(steps[1].target?.contains("圆形") == true && steps[1].unconfirmedClick == true)
        precondition(AssistantAPI.historicalTarget(click, in: steps) == nil)
        precondition(!steps[0].result.contains("#8 "))
        let view = steps[2].result
        precondition(view.contains("x≈310×2") && view.contains("x≈580×2"))
        precondition(view.contains("点过x=310") && view.contains("选择可能暂存"))
        precondition(view.components(separatedBy: "\n").filter { $0.hasPrefix("#") }.sorted() == rows.sorted())
        print("OK picker keeps both columns and the pending selection, expires old targets")
        let numbers = [
            "#1 AXStaticText 31 g3.1 @220,410 AXList[3] 可点 组仍可见",
            "#2 AXStaticText 30 g3.2 @219,380 AXList[3] 可点 上次点按 组仍可见",
            "#3 AXStaticText 30 g4.1 @621,410 AXListBox[4] 可点 组仍可见",
            "#4 AXStaticText 20 g4.2 @620,380 AXListBox[4] 可点 组仍可见",
            "#5 AXStaticText 40 g4.3 @621,470 AXListBox[4] 不可见 组仍可见"
        ]
        let grouped = AssistantAPI.groupedObservation(numbers.joined(separator: "\n"))
        precondition(grouped.contains("当前可见的数字列"))
        precondition(grouped.contains("g3 x≈219 有点按记录 自上而下 30、31"))
        precondition(grouped.contains("g4 x≈620 自上而下 20、30") && !grouped.contains("30、40"))
        precondition(grouped.contains("30、31  对应本轮编号 #2、#1"))
        precondition(grouped.contains("20、30  对应本轮编号 #4、#3"))
        let disabled = numbers.reversed().joined(separator:"\n")
            .replacingOccurrences(of:"AXListBox[4] 可点",with:"AXListBox[4] 禁用")
        let columns = AssistantAPI.groupedObservation(disabled)
        precondition(columns.contains("20、30  对应本轮编号 —、—"))
        let summary = columns.components(separatedBy:"纵向对齐线索").first!
        precondition(!summary.contains("#4") && !summary.contains("#5"))
        precondition(grouped.components(separatedBy: "\n").filter { $0.hasPrefix("#") }.sorted() == numbers.sorted())
        let fresh = numbers.joined(separator: "\n")
            .replacingOccurrences(of:" 上次点按",with:"")
            .replacingOccurrences(of:" 组仍可见",with:"")
        let scrolled = AssistantAPI.groupedObservation(fresh)
        precondition(scrolled.contains("当前列表组 g3") && scrolled.contains("自上而下 20、30"))
        precondition(!scrolled.contains("新增") && !scrolled.contains("点按记录"))
        let old = AssistantAgent.observationSignature(numbers[0])
        precondition(old == AssistantAgent.observationSignature("#9 AXStaticText 31 g9.1 @220,410 AXList[8] 可点 组仍可见"))
        precondition(old != AssistantAgent.observationSignature("#9 AXStaticText 32 g9.1 @220,410 AXList[8] 可点 组仍可见"))
        print("OK numeric lists keep duplicate labels in separate columns, visible values ordered by position")
    }

    static func checkListHistory() {
        let target="AXStaticText Red g8.3 @240,420 AXList[8] 可点 新出现"
        let click=AssistantStep(call:AssistantCall(action:"press",id:203),result:"sent",failed:false,target:target)
        let read=AssistantStep(call:AssistantCall(action:"screen"),result:"#300 r1c1 (240,420) Red",failed:false)
        let wheel=AssistantStep(call:AssistantCall(action:"scroll_item",id:204,text:"down"),result:"sent",failed:false,
                                target:"AXStaticText Small g4.1 @410,360 AXList[4] 可点")
        let next=AssistantStep(call:AssistantCall(action:"observe"),result:"#410 AXStaticText Medium g9.1 @410,360 可点",failed:false)
        func rendered(_ steps:[AssistantStep])->String {
            let context=AssistantContext(task:"Change a selection",updates:[],recent:[],environment:"test",steps:steps)
            return AssistantAPI.currentContext(context).steps.last!.result
        }
        precondition(rendered([click,read]).contains("x=240,y=420 点过「Red」"))
        let current=rendered([click,read,wheel,next])
        precondition(current.contains("滚动向下") && current.contains("点过「Red」"))
        precondition(!current.contains("#203") && !current.contains("#204") && current.contains("#410"))
        for boundary in ["activate","update","resume","select_window","replace"] {
            let change=AssistantStep(call:AssistantCall(action:boundary),result:"",failed:false)
            precondition(rendered([click,change,next])==next.result)
        }
        print("OK prior list operations survive OCR reads, expire on interruption, never reuse action IDs")
    }

    static func checkCompletionAfterList() throws {
        let press=AssistantStep(call:AssistantCall(action:"press",id:34),result:"sent",failed:false,
                                target:"AXStaticText Green g3.1 @325,420 AXList[3] 可点")
        func payload(_ rows:String) throws -> (String,String) {
            let current=AssistantStep(call:AssistantCall(action:"observe"),result:rows,failed:false)
            let context=AssistantContext(task:"Set color",updates:[],recent:[],environment:"test",steps:[press,current])
            let request=try AssistantAPI.request(context,key:"offline-key")
            let body=try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
            let system=(body["messages"] as! [[String:String]])[0]["content"]!
            let thinking=(body["thinking"] as! [String:String])["type"]!
            return (system,thinking)
        }
        let open=try payload("#71 AXStaticText Green g9.1 @325,420 AXList[9] 可点 上次点按 组仍可见")
        let closed=try payload("#72 AXButton Green g1.1 @325,200 可按")
        precondition(open.1=="enabled" && closed.1=="disabled")
        precondition(closed.0.contains("若全部目标已经读回则立即 finish"))
        precondition(open.0.contains("目标未回填"))
        let picker = try payload("#30 AXStaticText 7 g2.1 @310,120 AXList[2] 可点\n#31 AXStaticText 9 g2.2 @310,180 AXList[2] 可点\n#32 AXStaticText 3 g1.1 @110,120 AXList[1] 可点\n#33 AXStaticText 5 g1.2 @110,180 AXList[1] 可点")
        precondition(picker.0.contains("当前有多列选项") && picker.1=="enabled")
        precondition(!closed.0.contains("当前有多列选项"))
        let unchanged=try payload("连续 3 次观察到相同内容，仅使用本次编号。\n#3 AXButton Green g1.1 @210,120 可按")
        precondition(!unchanged.0.contains("当前有多列选项"))
        print("OK a past list click alone cannot keep the reasoning loop open after field readback")
    }

    static func checkPrivacy() throws {
        let key="fixture-value-only"
        let defaults=UserDefaults(suiteName:UUID().uuidString)!
        let tools=["read_file","clipboard_read","clipboard_write","vision"]
        let history=tools.map{AssistantStep(call:AssistantCall(action:$0,text:"sample-input"),result:"sample-output",failed:false)}
        let context=AssistantContext(task:"test",updates:[AssistantUpdate(text:"token=masked-sample",question:nil)],
            recent:[AssistantTurn(task:"example",result:"password=masked-sample")],environment:key,steps:history)
        let filtered=AssistantAPI.filteredContext(context,key:key,defaults:defaults)
        precondition(filtered.steps.allSatisfy{$0.call.text==nil && !$0.result.contains("sample-output")})
        let payload=String(decoding:try JSONEncoder().encode(filtered),as:UTF8.self)
        precondition(!payload.contains(key) && !payload.contains("masked-sample"))
        do {
            _=try AgentAPI.request("search token=masked-sample",history:[],observation:AgentObservation(),key:key)
            preconditionFailure("Sensitive nested search was accepted")
        } catch is Issue {}
        print("OK disabled tool results removed, recent turns and amendments masked, private nested search rejected")
    }

    static func checkMemoryRevocation() async throws {
        let context=AssistantContext(task:"Choose the display format",updates:[],recent:[],
                                     environment:"fixture",steps:[],taskMemory:["partial choice"])
        var notes=["use compact dates","password=forbidden-sample",String(repeating:"x",count:241)]
        var count=0
        let reply=try await AssistantAPI.decision(context,key:"offline",preferences:{notes}) { request in
            count+=1
            let packet=try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
            let messages=packet["messages"] as! [[String:String]]
            precondition(!messages[0]["content"]!.contains("use compact dates"))
            let input=try JSONSerialization.jsonObject(with:Data(messages[1]["content"]!.utf8)) as! [String:Any]
            precondition(input["taskMemory"] as? [String]==["partial choice"])
            if count==1 {
                precondition(input["savedPreferences"] as? [String]==["use compact dates"])
                notes.removeAll()
            } else {
                precondition(input["savedPreferences"]==nil)
            }
            let message=count==1 ? "malformed" : #"{"action":"observe"}"#
            return (try JSONSerialization.data(withJSONObject:["model":"fixture","choices":[["message":["content":message]]]]),200)
        }
        precondition(count==2 && reply.call.action=="observe" && context.savedPreferences==nil)
        print("OK manual preferences kept out of system instructions and refreshed before a model retry")
    }

    static func checkAmendment() async throws {
        let session = AssistantSession()
        do {
            _ = try await session.run(revision: 0) {
                session.amend("改成方形", question: nil)
                return AssistantCall(action: "press", id: 8)
            }
            preconditionFailure("A superseded decision must never reach a tool")
        } catch {
            precondition(session.revision == 1)
        }
        let current = try await session.run(revision: 1) { AssistantCall(action: "observe") }
        precondition(current.action == "observe")
        print("OK live amendment discards a late decision and accepts a new one")
    }

    // A committed interaction must survive more than one history window
    // of identical reads. Only the most recent target ID can remain live.
    static func checkDuplicateReads() async throws {
        let reader=Repeater()
        let agent=AssistantAgent(reader,session:AssistantSession(),key:{"offline"},gate:Takeover(input:{0}),
            decide:{ context,_ in
                if reader.reads==1 && !reader.pressed {return AssistantReply(call:AssistantCall(action:"press",id:1))}
                if reader.reads<18 {return AssistantReply(call:AssistantCall(action:"observe"))}
                precondition(context.steps.map(\.call.action)==["observe","press","observe","reassess"])
                let latest=AssistantAPI.currentContext(context).steps[2].result
                precondition(latest.contains("#18 ") && !latest.contains("#17 ") && latest.contains("点过「Blue」"))
                for retry in [false,true] {
                    let request=try AssistantAPI.request(context,key:"offline",correctFormat:retry)
                    let body=try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
                    let system=(body["messages"] as! [[String:String]])[0]["content"]!
                    precondition(system.contains("不要再次原样观察") && system.contains("格式无法解析")==retry)
                }
                return AssistantReply(call:AssistantCall(action:"finish",text:"done"))
            },pause:{throw $0})
        let result=try await agent.run("Inspect selection",recent:[],input:.text,progress:{_ in})
        precondition(reader.pressed && reader.reads==18 && result.timing.count==20)
        print("OK identical scans keep the prior action, newest IDs, retry hints and request count")
    }

    @MainActor private final class Repeater:AssistantToolbox {
        let environment="fixture"
        var reads=0
        var pressed=false
        func perform(_ call:AssistantCall) async throws -> AssistantToolResult {
            if call.action=="press" {
                precondition(!pressed && reads==1 && call.id==1)
                pressed=true
                return AssistantToolResult("sent")
            }
            precondition(call.action=="observe")
            reads+=1
            return AssistantToolResult("#\(reads) AXStaticText Blue g\(reads).1 @210,420 AXList[\(reads)] 可点")
        }
        func close() {}
    }

    private static func checkWindowHints() throws {
        func prompt(_ steps:[AssistantStep],retry:Bool=false) throws -> String {
            let context=AssistantContext(task:"List documents",updates:[],recent:[],environment:"test",steps:steps)
            let req=try AssistantAPI.request(context,key:"fixture",correctFormat:retry)
            let packet=try JSONSerialization.jsonObject(with:req.httpBody!) as! [String:Any]
            return (packet["messages"] as! [[String:String]])[0]["content"]!
        }
        let listing=AssistantStep(call:AssistantCall(action:"windows"),result:"#7 AXWindow Document 当前\n#8 AXWindow Library",failed:false)
        let observe=AssistantStep(call:AssistantCall(action:"observe"),result:listing.result,failed:false)
        let failure=AssistantStep(call:listing.call,result:listing.result,failed:true)
        let note=AssistantStep(call:AssistantCall(action:"reassess"),result:"",failed:false)
        let wait=AssistantStep(call:AssistantCall(action:"wait"),result:"",failed:false)
        let clock=AssistantStep(call:AssistantCall(action:"clock"),result:"",failed:false)
        let update=AssistantStep(call:AssistantCall(action:"update"),result:"",failed:false)
        let failedWait=AssistantStep(call:wait.call,result:"",failed:true)
        for retry in [false,true] {
            for (steps,active) in [([listing],true),([listing,note],true),([listing,wait,clock,note],true),
                ([listing,failedWait],false),([listing,update,clock],false),([listing,observe],false),([failure],false)] {
                let system=try prompt(steps,retry:retry)
                precondition(system.contains("使所有窗口编号失效")==active && !system.contains("Document") && !system.contains("可选整数"))
            }
        }
        print("OK window tool guidance follows only an active listing, with no captions copied to system messages")
    }

    @MainActor private final class WindowFixture:AssistantToolbox {
        let environment="test"
        var reads=0
        var switches=0
        var latest:Int?
        var closed=false
        func perform(_ call:AssistantCall) async throws -> AssistantToolResult {
            if call.action=="select_window" {
                precondition(call.id==latest && latest != nil)
                latest=nil
                switches+=1
                return AssistantToolResult("sent")
            }
            reads+=1
            if call.action=="windows" {
                latest=reads
                return AssistantToolResult("#\(reads) AXWindow Library\n#\(reads+1000) AXWindow Document 当前\n可用 select_window(id) 切窗。")
            }
            precondition(call.action=="observe")
            latest=nil
            return AssistantToolResult("#\(reads) AXButton Sample g\(reads).1 @100,340 可按")
        }
        func close() {closed=true}
    }

    private static func windowCycle() async throws {
        let tools=WindowFixture()
        var calls=0
        let agent=AssistantAgent(tools,session:AssistantSession(),key:{"offline"},gate:Takeover(input:{0}),
            decide:{ context,_ in
                calls+=1
                if tools.switches==1 {
                    if context.steps.last?.call.action=="select_window" {return AssistantReply(call:AssistantCall(action:"windows"))}
                    precondition(context.steps.last?.result.hasPrefix("#32 ")==true)
                    return AssistantReply(call:AssistantCall(action:"finish",text:"done"))
                }
                if tools.reads>=4 {
                    let rendered=AssistantAPI.currentContext(context)
                    let views=rendered.steps.filter{["observe","windows"].contains($0.call.action)}
                    precondition(views.count==2 && views.last!.result.contains("交替观察中累计"))
                    precondition(!views[0].result.contains("#") && !views[0].result.contains("仅使用本次编号") &&
                                 !views[0].result.contains("可用 select_window"))
                    precondition(views[1].result.contains("#\(tools.reads) "))
                    let request=try AssistantAPI.request(context,key:"offline")
                    let body=try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
                    let system=(body["messages"] as! [[String:String]])[0]["content"]!
                    precondition(system.contains("不要再次原样观察"))
                    precondition(system.contains("使所有窗口编号失效")==(!tools.reads.isMultiple(of:2)))
                }
                if tools.reads==31 {return AssistantReply(call:AssistantCall(action:"select_window",id:31))}
                return AssistantReply(call:AssistantCall(action:tools.reads.isMultiple(of:2) ? "windows":"observe"))
            },pause:{throw $0})
        let result=try await agent.run("Inspect other windows",recent:[],input:.text,progress:{_ in})
        precondition(tools.closed && tools.reads==32 && tools.switches==1 && calls==34 && result.timing.count==calls)
        print("OK alternating scans expire old windows, keep the latest IDs, reset after a switch and charge each request")
    }

    static func checkProgress(looping: Bool) async throws {
        let reader = Reader(looping: looping)
        var reassessed = false
        let agent = AssistantAgent(reader, session: AssistantSession(), key: { "offline" },
            gate: Takeover(input: { 0 }), decide: { context, _ in
                if context.steps.last?.call.action == "reassess" { reassessed = true }
                // Bound the fixture even if progress detection regresses.
                let call = reader.reads < 42 ? AssistantCall(action: "observe") : AssistantCall(action: "finish", text: "done")
                return AssistantReply(call: call)
            }, pause: { reason in throw reason })
        do {
            let result = try await agent.run("Read pages", recent: [], input: .text, progress: { _ in })
            precondition(!looping && reader.reads == 42 && !reassessed && result.timing.ok)
            print("OK new pages continue beyond 36 decisions")
        } catch AssistantPause.manual {
            precondition(looping && reassessed && reader.reads < 42)
            print("OK repeated pages with changing IDs trigger reassessment and a pause")
        }
        precondition(reader.closed)
    }
}
