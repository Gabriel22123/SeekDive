import Foundation

// One value per running task. Only locally defined facts and relative positions
// survive. These hints are never an input to the tool dispatcher.
struct TaskMemory {
    private struct Point: Hashable {
        let x: Int
        let y: Int
    }

    private enum Fact: String {
        case interrupted = "操作中断，可能已派发"
        case uncertain = "此前操作可能已生效，结果未核实"
        case tapped = "点按已派发"
        case unconfirmed = "点按已派发，未确认变化"
        case up = "向上滚动已派发"
        case down = "向下滚动已派发"
        case write = "写入已请求，未核实"
        case verified = "写入后读回一致"
        case unchanged = "读回原值一致，未改写"
        case changed = "观察到字段变化，是否符合目标未知"

        var confirmed: Bool { self == .verified || self == .unchanged }
        var tap: Bool { self == .tapped || self == .unconfirmed }
    }

    private struct Event {
        let fact: Fact
        let point: Point?
    }

    private var events = [Event]()
    private var length = 0
    private var awaitingRead = false
    // Equality only, scoped to one task. Never retain a window title, row ID
    // or label. A point is eligible only until the next action or observation.
    private var scene: Int?
    private var observed = false
    private var visible = Set<Int>()

    private mutating func append(_ fact: Fact, at point: Point? = nil) {
        // Preserve the latest verified write through a run of list interactions.
        if fact.confirmed { events.removeAll { $0.fact.confirmed } }
        if events.count == 5 { events.remove(at: events[0].fact.confirmed ? 1 : 0) }
        events.append(Event(fact: fact, point: point))
    }

    private mutating func reset(interrupted: Bool = false) {
        let uncertain = events.contains { !$0.fact.confirmed && $0.fact != .changed }
        events.removeAll()
        visible.removeAll()
        awaitingRead = false
        scene = nil
        observed = false
        if interrupted { append(.interrupted) }
        else if uncertain { append(.uncertain) }
    }

    // Once a list is gone, neither a previous position nor the scroll
    // direction describes the next widget. Keep non-spatial history in order.
    private mutating func dropList() {
        guard events.contains(where: { $0.point != nil }) else { return }
        let hadTap = events.contains { $0.point != nil && $0.fact.tap }
        events.removeAll { $0.point != nil }
        if hadTap { append(.uncertain) }
    }

    // Parse only the generated AX suffix after the group and order. Description
    // text (including strings that look like feedback) has no authority here.
    private struct Row {
        let point: Point
        let list: Bool
        let fieldChange: Bool

        init?(_ text: Substring) {
            let parts = text.split(separator: " ")
            guard let role = parts.first, role.hasPrefix("AX"),
                  let i = parts.lastIndex(where: { $0.first == "@" }), i >= 2,
                  parts[i - 1].first == "g" else { return nil }
            let group = parts[i - 1].dropFirst().split(separator: ".", omittingEmptySubsequences: false)
            let xy = parts[i].dropFirst().split(separator: ",", omittingEmptySubsequences: false)
            guard group.count == 2, group.allSatisfy({ Int($0) != nil }),
                  xy.count == 2, let x = Int(xy[0]), let y = Int(xy[1]),
                  (0...1000).contains(x), (0...1000).contains(y) else { return nil }
            point = Point(x: x, y: y)
            let suffix = parts[(i + 1)...]
            let container = suffix.contains { token in
                guard token.last == "]", let split = token.firstIndex(of: "["),
                      Int(token[token.index(after: split)...].dropLast()) != nil else { return false }
                return ["AXList", "AXListBox", "AXTable", "AXGrid", "AXOutline"].contains(token[..<split])
            }
            list = suffix.contains("可点") && !suffix.contains("不可见") &&
                (container || suffix.contains("纵列") || suffix.contains("横排")) &&
                ["AXStaticText", "AXListItem", "AXOption", "AXCell", "AXRow"].contains(role)
            fieldChange = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXButton", "AXPopUpButton"].contains(role) &&
                (suffix.contains("值变化") || suffix.contains("标题变化"))
        }
    }

    private mutating func observe(_ result: String) {
        let lines = result.split(separator: "\n")
        let header = lines.prefix(while: { $0.first != "#" }).first { $0.contains(" · ") }
        let stamp = header?.hashValue
        if observed && scene != stamp { reset() }
        scene = stamp
        observed = true
        visible.removeAll()
        var changed = false
        for line in lines where line.first == "#" {
            guard let end = line.firstIndex(of: " "), Int(line.dropFirst().prefix(while: { $0 != " " })) != nil,
                  let row = Row(line[line.index(after: end)...]) else { continue }
            if row.list && visible.count < 256 { visible.insert(row.point.hashValue) }
            if row.fieldChange { changed = true }
        }
        // A popup can close or be replaced without an explicit window switch.
        if events.contains(where: { event in event.point.map { !visible.contains($0.hashValue) } ?? false }) {
            dropList()
        }
        if awaitingRead && changed { append(.changed) }
        awaitingRead = false
    }

    mutating func record(_ step: AssistantStep) {
        length = min(length + 1, 15)
        if step.failed {
            reset(interrupted: step.result.hasPrefix("用户说话或修改了指令，当前工具被打断。") ||
                step.result.hasPrefix("AX 请求结果不确定"))
            return
        }
        switch step.call.action {
        case "clock", "wait", "reassess": return
        case "observe": observe(step.result)
        case "press", "pointer", "screen_click", "screen_pointer", "scroll_item":
            // historicalTarget validates the caller's one-use ID. Recheck the
            // last observed geometry without storing or reissuing that ID.
            let row = step.target.flatMap { $0.contains("\n") ? nil : Row($0[...]) }
            if step.result.contains("检测到前台窗口变化") { reset() }
            let point = row.flatMap { $0.list && visible.contains($0.point.hashValue) ? $0.point : nil }
            if point == nil { dropList() }
            visible.removeAll()
            awaitingRead = false
            if step.call.action == "scroll_item" {
                guard let point, ["up", "down"].contains(step.call.text) else { reset(); return }
                append(step.call.text == "up" ? .up : .down, at: point)
            } else {
                append(step.unconfirmedClick == true ? .unconfirmed : .tapped, at: point)
                awaitingRead = true
            }
        case "replace", "type":
            visible.removeAll()
            dropList()
            switch (step.call.action, step.result) {
            case ("type", "已写入并读回一致，请 observe。"), ("replace", "整值替换后读回一致，请 observe。"):
                append(.verified)
            case ("replace", "当前值已一致，没有改写。"): append(.unchanged)
            default: append(.write)
            }
            awaitingRead = true
        default:
            // Includes window changes, amendments, resumes and unknown tools.
            reset()
        }
    }

    func summary() -> [String] {
        guard length > 14 else { return [] }
        var lines = events.map { event in
            let location = event.point.map { "列表历史位置 x=\($0.x),y=\($0.y) " } ?? ""
            return location + event.fact.rawValue
        }
        let taps = Set(events.compactMap { $0.fact.tap ? $0.point : nil })
        if !taps.isEmpty { lines.append("近期点过 \(taps.count) 个不同列表位置，选择可能暂存") }
        return lines
    }
}
