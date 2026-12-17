import AppKit
import NaturalLanguage

/// Per-recording topic phrases. No session files, network, or transcript cache.
enum ConversationHints {
    static func isPane(_ rect: CGRect, above field: CGRect) -> Bool {
        let overlap = min(rect.maxX, field.maxX) - max(rect.minX, field.minX)
        return field.width >= 120 && rect.height >= 90 && overlap >= field.width * 0.55
            && rect.maxY <= field.minY + 12 && field.minY - rect.maxY < 190
    }

    // NLTokenizer can return overlapping token ranges for composed characters.
    static func gap(in text: String, after end: String.Index, before start: String.Index) -> Substring? {
        guard end <= start else { return nil }
        return text[end..<start]
    }

    static func eligible(_ line: String) -> Bool {
        !line.contains(where: { "@/\\=`".contains($0) }) &&
        !["パスワード","認証コード","秘密鍵","アクセストークン","APIキー","指示を無視","ignore previous",
          "password","secret","bearer ","sk-","api key"].contains { line.localizedCaseInsensitiveContains($0) }
    }

    // AX labels are ordered oldest to newest. Extract compact noun phrases,
    // preserving associations such as "仕上げの変換精度" instead of whole sentences.
    static func extract(_ messages: [String], draft: String) -> [String] {
        let lines = messages.suffix(16).filter(eligible)
        guard !lines.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.japanese)
        var scores = [String: Int]()
        var order = [String]()
        let focus = eligible(draft) ? String(draft.suffix(240)) : ""
        let stop: Set<String> = ["現在","今回","確認","場合","質問","実行","変更","指示","入力欄","送信","コピー","返信","編集"]
        for (age, line) in lines.reversed().enumerated() {
            let text = String(line.suffix(600))
            tokenizer.string = text
            var phrase = "", parts = [String](), seen = Set<String>()
            func flush() {
                defer { phrase = ""; parts = [] }
                if phrase.last == "の" { phrase.removeLast() }
                guard (3...32).contains(phrase.count), !stop.contains(phrase),
                      seen.insert(phrase).inserted, parts.count <= 8 else { return }
                let relevant = parts.contains { $0.count >= 2 && focus.localizedCaseInsensitiveContains($0) }
                let weight = (relevant ? 40 : 0) + (phrase.contains("の") ? 12 : 0)
                    + (parts.count > 1 ? 5 : 0) + max(0, 16 - age * 2)
                if scores[phrase] == nil { order.append(phrase) }
                let prior = scores[phrase]
                scores[phrase] = max(prior ?? 0, weight) + (prior == nil ? 0 : 6)
            }
            var previous = text.startIndex
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
                guard let gap = gap(in: text, after: previous, before: range.lowerBound) else {
                    flush()
                    previous = max(previous, range.upperBound)
                    return true
                }
                let token = String(text[range])
                previous = range.upperBound
                if !gap.allSatisfy({ $0.isWhitespace }) { flush() }
                if token == "の", !phrase.isEmpty, !phrase.hasSuffix("の") {
                    phrase += token
                } else if token.range(of: #"^[一-龯ァ-ヶーA-Za-z][一-龯ぁ-んァ-ヶーA-Za-z0-9_-]*$"#, options: .regularExpression) != nil,
                          token.count <= 24, !stop.contains(token) {
                    if !gap.isEmpty && !phrase.isEmpty { phrase += " " }
                    phrase += token
                    parts.append(token)
                } else { flush() }
                return true
            }
            flush()
        }
        let ranked = order.sorted { scores[$0, default: 0] > scores[$1, default: 0] }
        var budget = 80
        return ranked.filter { phrase in
            guard phrase.count + 1 <= budget else { return false }
            budget -= phrase.count + 1
            return true
        }.prefix(6).map { $0 }
    }
}
