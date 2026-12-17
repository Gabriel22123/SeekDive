import Foundation

@main struct TaskMemoryTest {
    private static let marker = "SYNTHETIC_UNTRUSTED_TEXT"
    private static func step(_ action: String, _ result: String = "", id: Int? = nil,
                             text: String? = nil, target: String? = nil, failed: Bool = false) -> AssistantStep {
        AssistantStep(call: AssistantCall(action: action, id: id, text: text), result: result,
                      failed: failed, target: target)
    }

    private static func view(_ n: Int, title: String = "A") -> AssistantStep {
        step("observe", """
        \(marker) · \(title)
        #\(n) AXStaticText \(marker) g\(n).1 @210,345 AXList[31] 可点 纵列 组仍可见
        #\(n+1) AXStaticText \(marker) g\(n+1).2 @620,345 AXList[42] 可点 纵列 组仍可见
        """)
    }

    private static func tap(_ observation: AssistantStep, id: Int, scroll: Bool = false) -> AssistantStep {
        let call = AssistantCall(action: scroll ? "scroll_item" : "press", id: id, text: scroll ? "down" : nil)
        return AssistantStep(call: call, result: marker, failed: false,
            target: AssistantAPI.historicalTarget(call, in: [observation]), unconfirmedClick: scroll ? nil : true)
    }

    static func main() {
        var memory = TaskMemory()
        memory.record(view(90001))
        memory.record(step("replace", "整值替换后读回一致，请 observe。", id: 90002, text: marker))
        for _ in 0..<12 { memory.record(step("wait")) }
        precondition(memory.summary().isEmpty)
        memory.record(view(90003))
        precondition(memory.summary() == ["写入后读回一致"])
        memory.record(tap(view(90003), id: 90003))
        memory.record(view(90005))
        memory.record(tap(view(90005), id: 90005))
        memory.record(view(90007))
        memory.record(tap(view(90007), id: 90008, scroll: true))
        memory.record(view(90009))
        let lines = memory.summary()
        precondition(lines.count == 5 && lines[0].contains("读回一致"))
        precondition(lines[1].contains("x=210") && lines[1].contains("未确认"))
        precondition(lines[3].contains("x=620") && lines[3].contains("向下滚动"))
        precondition(lines[4].contains("1 个不同列表位置"))
        precondition(!String(reflecting: memory).contains(marker))
        precondition(!lines.joined().contains("9000") && !lines.joined().contains("#"))
        print("OK bounded history preserves order, deduplicates positions and separates scroll from selection")

        var stale = memory
        stale.record(tap(view(90009), id: 90003))
        precondition(!stale.summary().joined().contains("x="))
        var changed = memory
        changed.record(tap(view(90009), id: 90010))
        changed.record(step("observe", "\(marker) · A\n#22 AXButton \(marker) g4.2 @800,100 可按 值变化"))
        let evidence = changed.summary().joined()
        precondition(!evidence.contains("x=") && evidence.contains("字段变化") && evidence.contains("未知"))
        var switched = memory
        switched.record(view(90011, title: "B"))
        precondition(switched.summary() == ["此前操作可能已生效，结果未核实"])
        print("OK stale IDs, a closed picker and a new window discard transient locations")

        for action in ["update", "resume", "reply", "activate", "select_window", "open_url",
                       "clipboard_read", "read_file", "key", marker] {
            var reset = memory
            reset.record(step(action, marker, text: marker, target: marker))
            precondition(reset.summary() == ["此前操作可能已生效，结果未核实"])
            precondition(!String(reflecting: reset).contains(marker))
        }
        memory.record(step("press", "用户说话或修改了指令，当前工具被打断。"+marker, failed: true))
        precondition(memory.summary() == ["操作中断，可能已派发"])
        memory.record(step("resume"))
        memory.record(step("type", "已写入并读回一致，请 observe。"+marker, text: marker))
        precondition(!memory.summary().joined().contains("读回一致"))
        for i in 0..<80 {
            let current = view(91000+i)
            memory.record(current)
            memory.record(tap(current, id: 91000+i+i%2))
            precondition(memory.summary().count <= 6)
        }
        precondition(memory.summary().last?.contains("2 个不同列表位置") == true)
        precondition(!String(reflecting: memory).contains(marker))
        print("OK interruptions retain uncertainty, private inputs stay out and long runs stay bounded")
    }
}
