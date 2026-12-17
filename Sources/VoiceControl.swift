import Foundation

/// Only a complete utterance can authorize a task. The controller still has to
/// compare the returned ASCII code with its current, unexpired challenge.
enum VoiceControl: Equatable {
    case confirm(String), invalidConfirmation, skip, clear, mute, stop

    private static let commands: [String: VoiceControl] = [
        "取消本条": .skip, "清空队列": .clear, "关闭麦克风": .mute, "全部停止": .stop
    ]
    // macOS dictation can transcribe 确认二十九 as 确定29. Both verbs
    // require the entire two-digit challenge, with no fuzzy matching.
    private static let approvalVerbs = ["确认", "确定"]
    // In the local dictation probe 十七 and 七十七 became 时期 and 期时期.
    // Keep these homophones out of prompts instead of accepting non-numbers.
    static let promptCodes = (10...99).filter { $0 != 17 && $0 != 77 }
    private static let fullWidth = Dictionary(uniqueKeysWithValues: zip("０１２３４５６７８９", "0123456789"))
    private static let numberCharacters = "0123456789零〇一二三四五六七八九十"

    // Enumerate exactly the permitted readings. Generic number formatters may
    // consume a numeric prefix, accept a sign, round or drop a leading zero.
    private static let codes: [String: String] = {
        let digits = Array("零一二三四五六七八九").map(String.init)
        var forms = [String: String]()
        for number in 10...99 {
            let tens = number / 10, ones = number % 10, code = String(number)
            forms[code] = code
            forms[digits[tens] + digits[ones]] = code
            if ones == 0 { forms[digits[tens] + "〇"] = code }
            let spoken = (tens == 1 ? "" : digits[tens]) + "十" + (ones == 0 ? "" : digits[ones])
            forms[spoken] = code
        }
        return forms
    }()

    static func parse(_ text: String) -> VoiceControl? {
        var phrase = ""
        for c in text.trimmingCharacters(in: .whitespacesAndNewlines) {
            if c.isWhitespace && !c.isNewline { continue }
            phrase.append(fullWidth[c] ?? c)
        }
        // Do not discard question marks, quotes, negation or internal punctuation.
        if let last = phrase.last, "。！!.".contains(last) { phrase.removeLast() }
        guard !phrase.isEmpty else { return nil }
        if let command = commands[phrase] { return command }
        // Dictation also produced 不要去忍30 and 不要去忍四时期.
        // These variants can only reject an utterance. Never normalize them
        // to a positive command or match them inside search terms.
        if let prefix = ["不要去忍", "不要去认"].first(where: phrase.hasPrefix),
           let first = phrase.dropFirst(prefix.count).first,
           numberCharacters.contains(first) || first == "时" || first == "期" {
            return .invalidConfirmation
        }
        if let verb = approvalVerbs.first(where: phrase.hasPrefix) {
            guard let code = codes[String(phrase.dropFirst(verb.count))] else { return .invalidConfirmation }
            return .confirm(code)
        }

        // Consume orphaned codes and malformed control phrases locally. Mentions
        // inside ordinary searches must not execute a control or swallow the task.
        if phrase.allSatisfy(numberCharacters.contains) || commands.keys.contains(where: phrase.hasPrefix) {
            return .invalidConfirmation
        }
        for command in commands.keys {
            if let marker = phrase.range(of: command),
               phrase[..<marker.lowerBound].range(of: #"(?:[，,。；;]|然后|再|接着|最后|并且|并)$"#,
                                                    options: .regularExpression) != nil {
                return .invalidConfirmation
            }
        }
        for verb in approvalVerbs {
            guard let marker = phrase.range(of: verb) else { continue }
            let before = phrase[..<marker.lowerBound]
            let after = phrase[marker.upperBound...]
            if before.range(of: #"(?:搜(?:索|一搜)?|查找|检索)(?:一下|下)?[：:「“"]?$"#,
                            options: .regularExpression) != nil { return nil }
            if after.isEmpty || after.hasPrefix("执行") ||
                after.first.map(numberCharacters.contains) == true {
                return .invalidConfirmation
            }
        }
        return nil
    }
}
