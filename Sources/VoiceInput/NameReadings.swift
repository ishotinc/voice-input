import Foundation
import CoreFoundation

/// 登録した読みと完全に一致する人名だけを、誤爆しない範囲で置き換える。
enum NameReadings {
    private struct Alias {
        let reading: String
        let spelling: String
    }

    private struct Candidate: Hashable {
        let range: NSRange
        let spelling: String
        let readingLength: Int
    }

    private struct Token {
        let range: NSRange
        let surface: String
        let readings: [String]
    }

    private static let honorifics = [
        "さん", "様", "さま", "氏", "くん", "君", "ちゃん", "先生",
        "社長", "部長", "代表", "会長", "取締役", "専務", "常務",
        "課長", "主任", "所長", "教授", "博士", "殿", "御中"
    ]

    private static let hiraganaParticles: Set<String> = ["は", "が", "を", "に", "と", "の", "へ", "で"]
    private static let nonHonorificWordStarts = [
        "ちゃんと", "様子", "様々", "様式", "様相", "様態", "氏名", "氏族", "君主",
        "代表的", "代表作", "代表例"
    ]

    static func apply(
        _ text: String,
        aliases: [String: String],
        lexicon: CorrectionCandidates.Lexicon? = nil
    ) -> String {
        guard !text.isEmpty, !aliases.isEmpty else { return text }

        let normalizedAliases = normalize(aliases)
        guard !normalizedAliases.isEmpty else { return text }

        // 空登録のときは辞書に触れない。辞書は候補がある場合だけ解決する。
        let dictionary = lexicon ?? CorrectionCandidates.lexicon
        let source = text as NSString
        var candidates = Set<Candidate>()

        let tokens = tokenize(text, lexicon: dictionary)
        for alias in normalizedAliases {
            collectKanaCandidates(alias, tokens: tokens, in: source, into: &candidates)
        }
        for alias in normalizedAliases {
            collectKanjiCandidates(alias, tokens: tokens, in: source, into: &candidates)
        }

        let protectedRanges = correctSpellingRanges(in: source, aliases: normalizedAliases)
        let safeCandidates = resolveConflicts(Array(candidates), protectedRanges: protectedRanges, in: source)
        guard !safeCandidates.isEmpty else { return text }

        let result = NSMutableString(string: text)
        for candidate in safeCandidates.sorted(by: { $0.range.location > $1.range.location }) {
            result.replaceCharacters(in: candidate.range, with: candidate.spelling)
        }
        return result as String
    }

    private static func normalize(_ aliases: [String: String]) -> [Alias] {
        var result = Set<String>()
        var normalized: [Alias] = []

        for (reading, spelling) in aliases {
            guard !reading.isEmpty, !spelling.isEmpty else { continue }
            let kana = hiragana(reading)
            guard kana.range(of: "^[ぁ-ゖー]+$", options: .regularExpression) != nil else { continue }
            let key = kana + "\u{0}" + spelling
            guard result.insert(key).inserted else { continue }
            normalized.append(Alias(reading: kana, spelling: spelling))
        }

        return normalized.sorted {
            if $0.reading != $1.reading { return $0.reading < $1.reading }
            return $0.spelling < $1.spelling
        }
    }

    private static func collectKanaCandidates(
        _ alias: Alias,
        tokens: [Token],
        in source: NSString,
        into candidates: inout Set<Candidate>
    ) {
        let katakana = katakanaForm(alias.reading)
        let forms = Array(Set([alias.reading, katakana])).sorted()

        for form in forms {
            var searchLocation = 0
            while searchLocation < source.length {
                let searchRange = NSRange(location: searchLocation, length: source.length - searchLocation)
                let match = source.range(of: form, options: [], range: searchRange)
                guard match.location != NSNotFound else { break }

                let hasMinimumLength = alias.reading.count > 2
                let hasHonorific = hasHonorific(after: match, in: source)
                let hiraganaMatch = isHiraganaOnly(source.substring(with: match))
                let hasBoundary = hiraganaMatch
                    ? hasHiraganaBoundaries(around: match, tokens: tokens, in: source)
                    : hasKatakanaBoundaries(around: match, in: source)
                if hasBoundary, hasMinimumLength || hasHonorific {
                    candidates.insert(Candidate(range: match, spelling: alias.spelling, readingLength: alias.reading.count))
                }
                searchLocation = match.location + 1
            }
        }
    }

    private static func collectKanjiCandidates(
        _ alias: Alias,
        tokens: [Token],
        in source: NSString,
        into candidates: inout Set<Candidate>
    ) {
        guard !tokens.isEmpty else { return }

        for start in tokens.indices {
            var combinations: Set<String> = [""]
            var joinedSurface = ""
            let last = min(tokens.count, start + 4)

            for index in start..<last {
                let token = tokens[index]
                if index > start, NSMaxRange(tokens[index - 1].range) != token.range.location {
                    break
                }

                joinedSurface += token.surface
                guard isKanjiOrKanaWordCharacters(joinedSurface) else { break }

                combinations = Set(combinations.flatMap { prefix in
                    token.readings.compactMap { reading in
                        let combined = prefix + reading
                        return alias.reading.hasPrefix(combined) ? combined : nil
                    }
                })
                guard !combinations.isEmpty else { break }

                guard combinations.contains(alias.reading), joinedSurface.unicodeScalars.contains(where: isHan) else { continue }
                let range = NSRange(
                    location: tokens[start].range.location,
                    length: NSMaxRange(token.range) - tokens[start].range.location
                )
                guard hasKanjiBoundaries(around: range, tokens: tokens, in: source) else { continue }
                let matchesLongNameRule = alias.reading.count >= 5
                    && (joinedSurface.count == alias.spelling.count || isKanjiOnly(joinedSurface))
                guard matchesLongNameRule || hasHonorific(after: range, in: source) else { continue }

                candidates.insert(Candidate(range: range, spelling: alias.spelling, readingLength: alias.reading.count))
            }
        }
    }

    private static func tokenize(_ text: String, lexicon: CorrectionCandidates.Lexicon) -> [Token] {
        let locale = Locale(identifier: "ja_JP") as CFLocale
        let source = text as NSString
        guard let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            text as CFString,
            CFRange(location: 0, length: source.length),
            kCFStringTokenizerUnitWord,
            locale
        ) else {
            return []
        }

        var tokens: [Token] = []
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let tokenRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard tokenRange.length > 0 else { continue }

            let range = NSRange(location: tokenRange.location, length: tokenRange.length)
            let surface = source.substring(with: range)
            var readings = Set((lexicon.surfaces[surface] ?? []).map(hiragana))
            if let transcription = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer,
                kCFStringTokenizerAttributeLatinTranscription
            ) as? String {
                let reading = hiraganaTranscription(transcription)
                if !reading.isEmpty {
                    readings.insert(reading)
                }
            }

            tokens.append(Token(range: range, surface: surface, readings: readings.sorted()))
        }
        return tokens
    }

    private static func correctSpellingRanges(in source: NSString, aliases: [Alias]) -> [NSRange] {
        let spellings = Set(aliases.map(\.spelling)).sorted()
        var ranges: [NSRange] = []

        for spelling in spellings where !spelling.isEmpty {
            var searchLocation = 0
            while searchLocation < source.length {
                let searchRange = NSRange(location: searchLocation, length: source.length - searchLocation)
                let match = source.range(of: spelling, options: [], range: searchRange)
                guard match.location != NSNotFound else { break }
                ranges.append(match)
                searchLocation = match.location + 1
            }
        }
        return ranges
    }

    private static func resolveConflicts(
        _ candidates: [Candidate],
        protectedRanges: [NSRange],
        in source: NSString
    ) -> [Candidate] {
        let eligible = candidates.filter { candidate in
            !isAlreadyCorrect(candidate, in: source)
                && !protectedRanges.contains { protectedRangeBlocks($0, candidate.range) }
        }
        guard eligible.count > 1 else { return eligible }

        let longestMatches = eligible.filter { candidate in
            !eligible.contains { other in
                other.readingLength > candidate.readingLength
                    && other.range.length > candidate.range.length
                    && NSLocationInRange(candidate.range.location, other.range)
                    && NSMaxRange(candidate.range) <= NSMaxRange(other.range)
            }
        }

        var conflicted = Set<Candidate>()
        for leftIndex in longestMatches.indices {
            for rightIndex in longestMatches.indices where rightIndex > leftIndex {
                let left = longestMatches[leftIndex]
                let right = longestMatches[rightIndex]
                guard rangesOverlap(left.range, right.range), left.spelling != right.spelling else { continue }
                conflicted.insert(left)
                conflicted.insert(right)
            }
        }

        let unambiguous = longestMatches.filter { !conflicted.contains($0) }
        var selected: [Candidate] = []
        for candidate in unambiguous.sorted(by: candidateComesFirst) {
            guard !selected.contains(where: { rangesOverlap($0.range, candidate.range) }) else { continue }
            selected.append(candidate)
        }
        return selected
    }

    private static func isAlreadyCorrect(_ candidate: Candidate, in source: NSString) -> Bool {
        source.substring(with: candidate.range) == candidate.spelling
    }

    private static func candidateComesFirst(_ left: Candidate, _ right: Candidate) -> Bool {
        if left.range.length != right.range.length { return left.range.length > right.range.length }
        if left.readingLength != right.readingLength { return left.readingLength > right.readingLength }
        if left.range.location != right.range.location { return left.range.location < right.range.location }
        return left.spelling < right.spelling
    }

    private static func rangesOverlap(_ left: NSRange, _ right: NSRange) -> Bool {
        left.location < NSMaxRange(right) && right.location < NSMaxRange(left)
    }

    private static func protectedRangeBlocks(_ protected: NSRange, _ candidate: NSRange) -> Bool {
        if protected == candidate { return true }
        let candidateContainsProtected = candidate.location <= protected.location
            && NSMaxRange(candidate) >= NSMaxRange(protected)
        return !candidateContainsProtected && rangesOverlap(protected, candidate)
    }

    private static func hasKatakanaBoundaries(around range: NSRange, in source: NSString) -> Bool {
        let before = character(before: range.location, in: source)
        let after = character(after: NSMaxRange(range), in: source)
        let leftBoundary = before.map { !isKatakanaOrLongVowel($0) } ?? true
        let rightBoundary = after.map { !isKatakanaOrLongVowel($0) } ?? true
        return leftBoundary && rightBoundary
    }

    private static func hasHiraganaBoundaries(around range: NSRange, tokens: [Token], in source: NSString) -> Bool {
        guard isTokenBoundary(at: range.location, tokens: tokens),
              isTokenBoundary(at: NSMaxRange(range), tokens: tokens),
              hasHonorific(after: range, in: source) else { return false }

        guard let before = character(before: range.location, in: source) else { return true }
        if isBoundaryCharacter(before) { return true }
        guard hiraganaParticles.contains(before),
              let beforeParticle = character(before: range.location - before.utf16.count, in: source) else {
            return false
        }
        return isHanOrKatakanaOrLatinLetterOrDigit(beforeParticle)
    }

    private static func hasKanjiBoundaries(around range: NSRange, tokens: [Token], in source: NSString) -> Bool {
        guard isTokenBoundary(at: range.location, tokens: tokens),
              isTokenBoundary(at: NSMaxRange(range), tokens: tokens) else { return false }

        guard let before = character(before: range.location, in: source),
              let scalar = before.unicodeScalars.first,
              isHan(scalar) else { return true }
        guard let previous = tokens.first(where: { NSMaxRange($0.range) == range.location }) else { return false }
        return (previous.surface.count >= 2 && isKanjiOnly(previous.surface))
            || ["私", "今", "朝", "昼", "夜"].contains(previous.surface)
    }

    private static func isTokenBoundary(at location: Int, tokens: [Token]) -> Bool {
        !tokens.contains {
            $0.range.location < location && location < NSMaxRange($0.range)
        }
    }

    private static func hasHonorific(after range: NSRange, in source: NSString) -> Bool {
        let suffix = source.substring(from: NSMaxRange(range))
        guard !nonHonorificWordStarts.contains(where: suffix.hasPrefix) else { return false }
        return honorifics.contains(where: suffix.hasPrefix)
    }

    private static func isBoundaryCharacter(_ value: String) -> Bool {
        guard let scalar = value.unicodeScalars.first else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
            || CharacterSet.punctuationCharacters.contains(scalar)
            || CharacterSet.symbols.contains(scalar)
    }

    private static func isHanOrKatakanaOrLatinLetterOrDigit(_ value: String) -> Bool {
        guard let scalar = value.unicodeScalars.first else { return false }
        let code = scalar.value
        return isHan(scalar)
            || isKatakana(scalar)
            || CharacterSet.decimalDigits.contains(scalar)
            || (0x0041...0x005A).contains(code)
            || (0x0061...0x007A).contains(code)
            || (0xFF21...0xFF3A).contains(code)
            || (0xFF41...0xFF5A).contains(code)
    }

    private static func isKatakanaOrLongVowel(_ value: String) -> Bool {
        guard let scalar = value.unicodeScalars.first else { return false }
        return isKatakana(scalar) || scalar == "ー" || scalar.value == 0xFF70
    }

    private static func isKatakana(_ scalar: Unicode.Scalar) -> Bool {
        (0x30A1...0x30FA).contains(scalar.value)
            || (0x30FD...0x30FF).contains(scalar.value)
            || (0xFF66...0xFF9D).contains(scalar.value)
    }

    private static func character(before location: Int, in source: NSString) -> String? {
        guard location > 0 else { return nil }
        let range = source.rangeOfComposedCharacterSequence(at: location - 1)
        return source.substring(with: range)
    }

    private static func character(after location: Int, in source: NSString) -> String? {
        guard location < source.length else { return nil }
        let range = source.rangeOfComposedCharacterSequence(at: location)
        return source.substring(with: range)
    }

    private static func isKanjiOnly(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            isHan(scalar)
        }
    }

    private static func isKanjiOrKanaWordCharacters(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy {
            isHan($0) || isKana($0) || $0 == "ー" || $0 == "々"
        }
    }

    private static func isHiraganaOnly(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { (0x3040...0x309F).contains($0.value) || $0 == "ー" }
    }

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400...0x4DBF).contains(scalar.value)
            || (0x4E00...0x9FFF).contains(scalar.value)
            || (0xF900...0xFAFF).contains(scalar.value)
            || [0x3005, 0x3006, 0x3007].contains(scalar.value)
    }

    private static func isKana(_ scalar: Unicode.Scalar) -> Bool {
        (0x3040...0x309F).contains(scalar.value)
            || (0x30A1...0x30FA).contains(scalar.value)
            || (0x30FD...0x30FF).contains(scalar.value)
    }

    private static func hiragana(_ value: String) -> String {
        let converted = NSMutableString(string: value)
        CFStringTransform(converted, nil, kCFStringTransformHiraganaKatakana, true)
        return converted as String
    }

    private static func katakanaForm(_ value: String) -> String {
        let converted = NSMutableString(string: value)
        CFStringTransform(converted, nil, kCFStringTransformHiraganaKatakana, false)
        return converted as String
    }

    private static func hiraganaTranscription(_ value: String) -> String {
        let converted = NSMutableString(string: value.lowercased())
        CFStringTransform(converted, nil, kCFStringTransformLatinHiragana, false)
        return hiragana(converted as String)
    }
}
