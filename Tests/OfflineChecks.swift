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
    static func main() async throws {
        checkPicker()
        checkListHistory()
        try checkPrivacy()
        try await checkAmendment()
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
