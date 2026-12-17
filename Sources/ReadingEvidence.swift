import Foundation

/// Only mask() is a model input. Excerpts and URLs stay on the Mac.
enum ReadingEvidence {
    // Private-use characters never enter this pipeline from a page or from a query.
    private static let match = "\u{e000}", compound = "\u{e001}", price = "\u{e002}"
    private static let pii = [
        #"(?i)[\w.%+\-]+@[a-z0-9.\-]+\.[a-z]{2,}"#,
        #"(?i)(?:(?:[a-z][a-z0-9+.\-]*:)?//|www\.|(?:[a-z0-9\-]+\.)+[a-z]{2,}(?![a-z]))[^\s,，。；;！？<>「」]*"#,
        #"(?:\+?\d[\s.()\-]*){6,}\d"#,
        #"(?i)(?:微信(?:号)?|微[信x]|vx|wx(?:id)?|v信|weixin|wechat|qq|手机(?:号)?|联系方式|电话|邮箱|电邮|telegram|whatsapp)\s*[:=号]?\s*[@+a-z0-9_.\-]{3,}"#,
        #"@[\p{L}\p{N}_\-.]+"#
    ]
    private static func normalize(_ raw: String) -> String {
        raw.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: #"[\p{Co}\p{Cf}\p{Cc}&&[^\s]]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
    private static func cleaned(_ raw: String, replacement: String) -> String {
        pii.reduce(normalize(raw)) { value, pattern in
            value.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
    }

    private static func window(_ text: String, query: String, width: Int) -> String {
        guard text.count > width else { return text }
        let center = query.isEmpty ? nil : text.range(of: query, options: .caseInsensitive)
        let found = center.map { text.distance(from: text.startIndex, to: $0.lowerBound) } ?? 0
        let start = min(text.count - width, max(0, found - max(0, width - query.count) / 2))
        let slice = text.dropFirst(start).prefix(width)
        return (start > 0 ? "…" : "") + slice + (start + width < text.count ? "…" : "")
    }

    static func excerpt(_ raw: String, query: String) -> String {
        window(cleaned(raw, replacement: " [已隐去] "), query: normalize(query), width: 138)
    }

    // The strings emitted by the tokenizer are all constants, never substrings from the page.
    private static let words: [String: String] = {
        let vocabulary = """
        出售 在售 卖出 卖掉 转卖 转让 转手 出手 出掉 急出 售卖 售出 已出 已售 已转 已卖 已售出 已卖出 已转让 售完 售罄 下架 已收 已购 已成交 交易完成 结束 已预订 预定
        求购 求收 收购 购买 想买 想收 征求 求助 回收 出租 求租 转租 交换 置换 赠送 免费 送人
        转发 转帖 帮转 代发 代卖 帮卖 帮出 朋友 同事 本人 个人 自用 闲置 全新 二手 自提 包邮 私聊 私信 联系 可议 价格 标价 原价 售价 到手价 面议 报价 低价 预算
        不是 并非 没有 不再 暂不 无意 无人 未 没 不 无 非 勿 别 禁止 拒绝 仅 只是 但 而是 还是 已经 已 还在 仍在 曾经 原来 现在
        有没有人 有没有 有人 有无 是否 哪里 吗 咨询 推荐 讨论 分享 经验 测评 评测 教程 配件 包装 故障 维修 需求 预售 出价 估价 需要 想要 想 打算 准备 可以 可
        """
        var words = Dictionary(uniqueKeysWithValues: vocabulary.split(whereSeparator: { $0.isWhitespace }).map { (String($0), String($0)) })
        for (word, label) in ["for sale":"出售", "selling":"出售", "sell":"出售", "sold":"已售", "sold out":"售罄",
                              "buy":"购买", "wtb":"求购", "wts":"出售", "wanted":"求购", "looking for":"求购",
                              "not":"不", "no":"无", "used":"二手", "repost":"转发", "free":"免费",
                              "出":"出", "收":"收", "转":"转", "卖":"卖", "买":"买", "求":"求",
                              match:"[检索词]", compound:"[复合词]", price:"[有价格]", "?":"疑问"] {
            words[word] = label
        }
        return words
    }()
    private static let tokenize: NSRegularExpression = {
        let pattern = words.keys.sorted { $0.count > $1.count }.map { NSRegularExpression.escapedPattern(for: $0) }
        return try! NSRegularExpression(pattern: pattern.joined(separator: "|"))
    }()
    private static func attached(_ c: Character?) -> Bool {
        guard let c else { return false }
        return c.isNumber || (c.isASCII && (c.isLetter || c == "_"))
    }

    static func mask(_ raw: String, query: String) -> String {
        let term = normalize(query).lowercased()
        let body = cleaned(raw, replacement: " ").replacingOccurrences(
            of: #"(?i)(?:作者|发帖人|用户名|昵称|author)\s*:\s*[^\s,。:;|]{1,60}"#, with: " ", options: .regularExpression)
        let text = window(body, query: term, width: 500).lowercased()
        var tagged = "", rest = text[...]
        // Preserve a lexical hit inside a longer model name, with its own ambiguity marker.
        if !term.isEmpty {
            while let range = rest.range(of: term), !range.isEmpty {
                let before = text[..<range.lowerBound], after = text[range.upperBound...]
                let left = before.last == "-" ? before.dropLast().last : before.last
                let right = after.first == "-" ? after.dropFirst().first : after.first
                tagged += rest[..<range.lowerBound]
                tagged += match
                if (attached(term.first) && attached(left)) || (attached(term.last) && attached(right)) {
                    tagged += compound
                }
                rest = rest[range.upperBound...]
            }
        }
        tagged += rest
        let amount = #"(?:[¥$€£]|(售价|标价|原价|价格|报价|预算|到手价)[: ]*)\s*\d+(?:[.,]\d+)*|\d+(?:[.,]\d+)*\s*(?:元|块钱?|人民币|刀|rmb|usd)"#
        tagged = tagged.replacingOccurrences(of: amount, with: "$1" + price, options: .regularExpression)
        var out = [String](), priorEnd: String.Index?
        for part in tokenize.matches(in: tagged, range: NSRange(tagged.startIndex..., in: tagged)) {
            guard let r = Range(part.range, in: tagged) else { continue }
            let key = String(tagged[r])
            guard let word = words[key] else { continue }
            let left = tagged[..<r.lowerBound].last, right = tagged[r.upperBound...].first
            if key.first?.isASCII == true && key != "?" && (attached(left) || attached(right)) { continue }
            if ["出", "收", "转", "卖", "买", "求"].contains(key) {
                if left?.isLetter == true && priorEnd != r.lowerBound { continue }
                if let right, right.isLetter && !"一台个件套只张闲二全吗的".contains(right) { continue }
            }
            if let end = priorEnd, tagged[end..<r.lowerBound].contains(where: { "。!?,;".contains($0) }) {
                out.append("；")
            }
            out.append(word)
            priorEnd = r.upperBound
        }
        if out.contains("[检索词]") && !out.contains("[有价格]") { out.append("[未见价格]") }
        return out.joined(separator: " ")
    }

    static func safeLink(_ candidate: URL, host: String) -> URL? {
        guard candidate.baseURL == nil, candidate.scheme?.lowercased() == "https",
              !host.isEmpty, !host.contains("%"), candidate.host(percentEncoded: true)?.lowercased() == host.lowercased(),
              candidate.user == nil, candidate.password == nil, candidate.port == nil || candidate.port == 443,
              let parts = URLComponents(url: candidate, resolvingAgainstBaseURL: false),
              route(parts.percentEncodedPath, query: parts.percentEncodedQuery) else { return nil }
        if var hash = parts.percentEncodedFragment, !hash.isEmpty {
            if hash.hasPrefix("!") { hash.removeFirst() }
            let split = hash.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            guard let path = split.first, !path.isEmpty,
                  route(String(path), query: split.count == 2 ? String(split[1]) : nil) else { return nil }
        }
        return candidate
    }

    private static func route(_ rawPath: String, query: String?) -> Bool {
        guard let path = rawPath.removingPercentEncoding,
              !path.contains("//"),
              path.range(of: #"\A[\p{L}\p{N}_./~\-]*\z"#, options: .regularExpression) != nil else { return false }
        let unsafe = #"(?i)(?:^|[/_.-])(?:login|logout|signin|signout|sso|oauth2?|auth|redirect|jump|callback|session(?:id)?|(?:access|refresh)?token|password|reset(?:password)?|delete|remove|edit|create|update|submit|upload|download|unsubscribe|admin)(?:$|[/_.-])"#
        guard !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              path.range(of: unsafe, options: .regularExpression) == nil else { return false }
        guard let query else { return true }
        var keys = Set<String>()
        for pair in query.split(separator: "&", omittingEmptySubsequences: false) {
            let fields = pair.split(separator: "=", maxSplits: 1)
            guard fields.count == 2 else { return false }
            let name = fields[0].lowercased()
            guard name.range(of: #"\A(?:(?:post|topic|article|detail|doc|thread|comment|content|note|message|object|group)_?|[ptcmr])?id\z"#, options: .regularExpression) != nil,
                  keys.insert(name).inserted,
                  fields[1].range(of: #"\A[A-Za-z0-9_\-]{1,96}\z"#, options: .regularExpression) != nil else { return false }
        }
        return !keys.isEmpty
    }
}
