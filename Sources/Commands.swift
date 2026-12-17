import Foundation

enum Navigation:String,CaseIterable {
    case all="全选",find="查找",tab="下一个控件",backTab="上一个控件",top="回到顶部",bottom="滚到底部",down="向下滚动",up="向上滚动"
    var key:UInt16 {
        switch self {
        case .all:return 0
        case .find:return 3
        case .tab,.backTab:return 48
        case .top:return 115
        case .bottom:return 119
        case .down:return 121
        case .up:return 116
        }
    }
}

enum Operation:Equatable {
    case activate,press(String),field(String),insert(String),navigate(Navigation)
    var title:String {
        switch self {
        case .activate:return "切换到所选窗口"
        case .press(let label):return "点击「"+label+"」"
        case .field(let label):return "聚焦「"+label+"」"
        case .insert(let text):return "在光标处输入「"+text+"」"
        case .navigate(let n):return n.rawValue
        }
    }
    var canContinue:Bool {
        switch self {
        case .activate,.navigate(.up),.navigate(.down),.navigate(.bottom),.navigate(.top):return true
        default:return false
        }
    }
    static func parse(_ text:String) throws -> Operation {
        var s=text.trimmingCharacters(in:.whitespacesAndNewlines)
        for p in ["请","帮我","先","再"] where s.hasPrefix(p) {s.removeFirst(p.count)}
        for verb in ["输入","键入","写入"] where s.hasPrefix(verb) {
            let value=String(s.dropFirst(verb.count)).trimmingCharacters(in:CharacterSet(charactersIn:" ：:「」“”"))
            guard !value.isEmpty,value.utf16.count<=500,!value.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)
            else {throw Issue("输入限 1 到 500 个字符，不能包含换行或控制键。")}
            return .insert(value)
        }
        s=Spoken.clean(s)
        let aliases:[String:Navigation]=["向下翻页":.down,"向上翻页":.up,"下翻":.down,"上翻":.up,
            "向下滚":.down,"向上滚":.up,"下一页":.down,"上一页":.up,"翻到最后":.bottom,
            "到底部":.bottom,"到顶部":.top,"按Tab":.tab,"按制表键":.tab,"打开查找":.find,"搜索":.find,"全部选中":.all]
        if ["切换窗口","切换到所选窗口","切到当前窗口","激活窗口","切到前台","切换到这个窗口"].contains(s) {return .activate}
        if let n=Navigation(rawValue:s) ?? aliases[s] {return .navigate(n)}
        for verb in ["聚焦","定位输入框"] where s.hasPrefix(verb) {
            let field=String(s.dropFirst(verb.count))
            guard !field.isEmpty else {throw Issue("请指定输入框名称。")}
            return .field(field)
        }
        let name=Spoken.label(s)
        guard !name.isEmpty, !s.hasPrefix("按键"), !s.hasPrefix("快捷键"), !s.hasPrefix("切换到")
        else {throw Issue("请先选择目标窗口，并使用支持的操作。")}
        return .press(name)
    }
    // Keep commas in a single dictation when there are no sequence markers.
    static func plan(_ text:String) throws -> [Operation] {
        let raw=text.trimmingCharacters(in:.whitespacesAndNewlines)
        if ["输入","键入","写入","请键入","请写入","请输入"].contains(where:raw.hasPrefix),
           !["然后","接着","再点","最后"].contains(where:raw.contains) {return [try parse(raw)]}
        return try Spoken.steps(raw).map(parse)
    }
}
