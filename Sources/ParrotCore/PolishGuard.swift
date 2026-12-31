import Foundation

/// Checks that a language model only tidied the dictated text.
///
/// Small models sometimes answer a dictated question, translate a word, or drop a clause.
/// The guard aligns both texts and demands a reason for every difference: what is gone must be a
/// hesitation, a repetition or something the speaker took back, and nothing may be new.
/// Otherwise the caller keeps the original words.
public enum PolishGuard {
    private static let negations = SpokenCorrection.denials
    private static let particles = Set("的得地了着就都那这是在吧呢啊呀嘛".map(String.init) + ["a", "an", "the", "to", "of", "and"])
    private static let harmless = Set("的得地着就在吧呢啊呀嘛".map(String.init) + ["a", "an", "the", "to", "of", "and"])
    private static let stutters = Set("我你他她它这那在是就要把们会有想的".map(String.init))
    private static let words = SpokenCorrection.phrases("对", "你知道", "well", "like", "you know")
    private static let openers = SpokenCorrection.phrases("so", "ok", "okay", "的话")
    private static let homophones = ["的得地", "做作", "像象", "以已", "帐账", "坐座"].map { Set($0.map(String.init)) }

    public enum Verdict: Equatable, Sendable {
        case refused
        case tidied
        case corrected
    }

    public static func accepts(raw: String, polished: String, vocabulary: [String] = []) -> Bool {
        judge(raw: raw, polished: polished, vocabulary: vocabulary) != .refused
    }

    public static func judge(raw: String, polished: String, vocabulary: [String] = []) -> Verdict {
        let spoken = SpokenToken.scan(raw)
        let tidied = SpokenToken.scan(polished), a = spoken.map(\.text), b = tidied.map(\.text)
        guard !a.isEmpty, !b.isEmpty else { return a.isEmpty && b.isEmpty ? .tidied : .refused }
        guard signs(raw) == signs(polished) else { return .refused }

        let corrections = resolved(SpokenCorrection.find(in: spoken), spoken)
        var partner = align(a, b)
        var words = a
        for correction in corrections where correction.marker.contains(where: { partner[$0] == nil }) {
            for i in correction.marker { words[i] = "" }
        }
        if words != a { partner = align(words, b) }

        // 不是我不想去 vs 不是，我不想去 are opposites.
        for case let (i, j?) in partner.enumerated() where i + 1 < a.count && j + 1 < b.count && spoken[i].ends != tidied[j].ends {
            if ["不", "没", "别"].contains(a[i]) || a[i] == "是" && i > 0 && a[i - 1] == "不" { return .refused }
            if i > 0, negations.contains(a[i - 1]), ["用", "要", "会", "有", "行", "能", "必", "好"].contains(a[i]), i == 1 || spoken[i - 2].ends { return .refused }
        }
        let isKept = partner.map { $0 != nil }

        // A question stays a question. Only what was taken back may lose its mark.
        let final = Array(raw)[(corrections.map(\.marker.upperBound).max().map { spoken[$0 - 1].place.upperBound } ?? 0)...]
        if polished.filter({ "？?".contains($0) }).count < final.filter({ "？?".contains($0) }).count { return .refused }
        var isExplained = isKept
        var isKnown = [Bool](repeating: false, count: b.count)
        for case let j? in partner { isKnown[j] = true }

        var isCorrected = false
        for correction in corrections {
            let isFromBefore = Set(partner[..<correction.marker.lowerBound].compactMap { $0 })
            guard let place = find(Array(a[correction.content]), in: b, over: isFromBefore),
                  correction.marker.contains(where: { !isKept[$0] }),
                  correction.number.map({ !isKept[$0] }) ?? true,
                  !saysTheSame(correction, a, isKept), !keepsDenial(correction, a, isKept), !losesDenial(correction, a, b, isKept),
                  (correction.from..<correction.marker.lowerBound).contains(where: { i in
                      !isKept[i] && !particles.contains(a[i]) && !SpokenCorrection.isWordless(a[i...i]) && b.filter({ $0 == a[i] }).count <= a[correction.right.lowerBound...].filter({ $0 == a[i] }).count
                  }),
                  clauses(spoken, correction.from..<correction.marker.lowerBound, without: isKept) <= clauses(spoken, correction.right.lowerBound..<a.count),
                  (correction.from..<correction.marker.lowerBound).filter({ !isKept[$0] }).count <= (correction.isLoose ? correction.right.count + 2 : 2 * max(4, correction.right.count)),
                  !correction.isLoose || a[..<correction.marker.lowerBound].indices.contains(where: { isKept[$0] && !SpokenCorrection.isWordless(a[$0...$0]) })
            else { continue }
            isCorrected = true
            let isThere = Set(place.map { b[$0] })
            for i in correction.from..<correction.right.upperBound where i < correction.content.lowerBound || isThere.contains(a[i]) { isExplained[i] = true }
            for j in place { isKnown[j] = true }
            let moved = (correction.from..<correction.marker.lowerBound).filter { !isKept[$0] && !a[$0].hasPrefix("#") }.map { a[$0] }
            for word in a[correction.right.lowerBound..<correction.content.lowerBound] + moved {
                if let j = b.indices.first(where: { !isKnown[$0] && b[$0] == word }) { isKnown[j] = true }
            }
        }

        if corrections.contains(where: { !$0.isLoose && $0.marker.allSatisfy { !isExplained[$0] } }) { return .refused }

        if !vocabulary.isEmpty {
            let vocabSet = Set(vocabulary.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
            let vocabCompact = Set(vocabulary.map { $0.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) } }.filter { $0.count >= 3 })
            var s = 0
            while s < a.count {
                guard !isExplained[s] else { s += 1; continue }
                var e = s
                while e < a.count, !isExplained[e] { e += 1 }
                let leftB = partner[..<s].compactMap { $0 }.max() ?? -1
                let rightB = partner[e...].compactMap { $0 }.min() ?? b.count
                let bIndices = ((leftB + 1)..<rightB).filter { !isKnown[$0] }
                if !bIndices.isEmpty && (e - s) <= 3 && bIndices.count <= 3 {
                    let rawSpan = a[s..<e].joined(separator: " ")
                    let polSpan = bIndices.map { b[$0] }.joined(separator: " ")
                    let polCompact = polSpan.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
                    let isVocabTarget = vocabSet.contains(polSpan.lowercased()) || vocabCompact.contains(polCompact)
                    if isVocabTarget && VocabularyMatcher.isPhoneticMatch(rawSpan, polSpan) {
                        for idx in s..<e { isExplained[idx] = true }
                        for j in bIndices { isKnown[j] = true }
                    }
                }
                s = e
            }
        }

        let letters = Array(raw)
        var loose: [Int] = []
        var start = 0
        while start < a.count {
            guard !isExplained[start] else { start += 1; continue }
            var end = start
            while end < a.count, !isExplained[end] { end += 1 }
            if (start..<end).contains(where: { spoken[$0].isNumber && !spoken[$0].ends }), !spoken[end - 1].ends { return .refused }
            if end - start == 1, ["到", "至"].contains(a[start]), start > 0, end < a.count, spoken[start - 1].isNumber, spoken[end].isNumber,
               let i = partner[start - 1], partner[end] == i + 1 { start = end; continue }
            let isRepeat = { (kept: Int, last: Int) in partner[kept].map { !tidied[$0].ends || spoken[last].ends } ?? true }
            guard isTidying(spoken, a, start..<end, &loose, isRepeat) else { return .refused }
            start = end
        }

        var added = 0
        for (j, word) in b.enumerated() where !isKnown[j] {
            let before = partner.lastIndex { $0.map { $0 < j } ?? false } ?? -1
            let after = partner.firstIndex { $0.map { $0 > j } ?? false } ?? a.count
            if let i = loose.firstIndex(where: { before < $0 && $0 < after && isHomophone(a[$0], word) }) {
                loose.remove(at: i)
            } else if !corrections.isEmpty, word == "and" {
                return .refused
            } else if harmless.contains(word), !(j > 0 && negations.contains(b[j - 1])), !(j + 1 < b.count && negations.contains(b[j + 1])) {
                added += 1
            } else { return .refused }
        }
        let isFine = added <= max(1, b.count / 10) && loose.allSatisfy { i in
            particles.contains(a[i]) && (a[i] != "是" || isCorrected) && !(i > 0 && negations.contains(a[i - 1])) && !(i + 1 < a.count && negations.contains(a[i + 1]))
                && !(a[i] == "a" && i > 0 && !spoken[i - 1].ends && letters[spoken[i].place.lowerBound] == "A")
        }
        return !isFine ? .refused : isCorrected ? .corrected : .tidied
    }

    private static func keepsDenial(_ it: SpokenCorrection, _ a: [String], _ isKept: [Bool]) -> Bool {
        guard !a[it.right].contains(where: negations.contains) else { return false }
        let anchor = a[..<it.marker.lowerBound].lastIndex(of: a[it.content.lowerBound]) ?? it.from
        return (max(0, min(it.from, anchor) - 1)..<max(anchor, it.from)).contains { isKept[$0] && negations.contains(a[$0]) }
    }

    private static func losesDenial(_ it: SpokenCorrection, _ a: [String], _ b: [String], _ isKept: [Bool]) -> Bool {
        let right = a[it.right]
        return !right.contains(where: negations.contains) && (it.from..<it.marker.lowerBound).contains {
            negations.contains(a[$0]) && !isKept[$0] && $0 + 1 < it.marker.lowerBound && b.contains(a[$0 + 1]) && !right.contains(a[$0 + 1])
        }
    }

    private static func clauses(_ tokens: [SpokenToken], _ range: Range<Int>, without isKept: [Bool]? = nil) -> Int {
        var count = 0, isHit = false
        for i in range {
            isHit = isHit || isKept.map { !$0[i] && !SpokenCorrection.isWordless([tokens[i].text]) } ?? true
            if isHit, tokens[i].ends || i + 1 == range.upperBound { count += 1; isHit = false }
        }
        return count
    }

    private static func signs(_ text: String) -> [String] {
        let chars = Array(text)
        return chars.indices.filter { i in
            if "$¥€£".contains(chars[i]) { return true }
            guard chars[i] == "-", i + 1 < chars.count, chars[i + 1].isNumber else { return false }
            return i == 0 || !(chars[i - 1].isASCII && chars[i - 1] != " " || SpokenNumber.isDigit(chars[i - 1]))
        }.map { String(chars[$0]) }.sorted()
    }

    private static func saysTheSame(_ it: SpokenCorrection, _ a: [String], _ isKept: [Bool]) -> Bool {
        var words = a[it.content]
        while let word = words.last, particles.contains(word) { words.removeLast() }
        guard !words.isEmpty, it.marker.lowerBound >= words.count,
              let k = (0...(it.marker.lowerBound - words.count)).last(where: { a[$0..<($0 + words.count)] == words }) else { return false }
        return !(k > 0 && negations.contains(a[k - 1]) && !isKept[k - 1])
    }

    private static func resolved(_ all: [SpokenCorrection], _ tokens: [SpokenToken]) -> [SpokenCorrection] {
        var out: [SpokenCorrection] = []
        for var correction in all.reversed() {
            if let next = out.last, next.marker.lowerBound == correction.right.upperBound { (correction.right, correction.content) = (next.right, next.content) }
            out.append(correction)
        }
        return out
    }

    private static func isTidying(_ spoken: [SpokenToken], _ all: [String], _ run: Range<Int>, _ loose: inout [Int], _ isRepeat: (Int, Int) -> Bool) -> Bool {
        for i in run {
            if let n = SpokenCorrection.prefix(words, all[i..<run.upperBound]), !spoken[i + n - 1].ends { return false }
            if SpokenCorrection.prefix(openers, all[i..<run.upperBound]) != nil, i > 0, !spoken[i - 1].ends, i == run.lowerBound { return false }
        }
        if all[run].contains(where: { ["这", "那"].contains($0) }), !spoken[run.upperBound - 1].ends,
           all.indices.dropLast().contains(where: { all[$0] == "这" && all[$0 + 1] == "个" }), all.indices.dropLast().contains(where: { all[$0] == "那" && all[$0 + 1] == "个" }) { return false }
        if ["那个", "这个"].contains(all[run].joined()), run.lowerBound > 0, !spoken[run.lowerBound - 1].ends {
            let clause = (spoken[..<run.lowerBound].lastIndex(where: \.ends) ?? -1) + 1
            if run.upperBound == all.count || spoken[run.upperBound - 1].ends && all[clause..<run.lowerBound].contains(where: negations.contains) { return false }
        }
        let pauses = spoken[run].contains(where: \.ends) || run.lowerBound > 0 && spoken[run.lowerBound - 1].ends
        let removed = Array(all[run])
        let rest = withoutFillers(removed)
        if rest.isEmpty { return true }
        if rest.count > 1, run.upperBound < all.count, stutters.contains(rest[0]), rest.allSatisfy({ $0 == all[run.upperBound] }) { return true }
        for words in [removed, rest] {
            let n = words.count
            if !pauses, words.contains(where: negations.contains) || n == 1 && words[0].first?.isASCII == false && !stutters.contains(words[0]) { continue }
            if run.upperBound + n <= all.count, Array(all[run.upperBound..<(run.upperBound + n)]) == words, isRepeat(run.upperBound + n - 1, run.upperBound + n - 1) { return true }
            if run.lowerBound >= n, Array(all[(run.lowerBound - n)..<run.lowerBound]) == words, isRepeat(run.lowerBound - 1, run.upperBound - 1) { return true }
        }
        guard rest.count == 1, !rest[0].hasPrefix("#"), !negations.contains(rest[0]) else { return false }
        loose += run.filter { all[$0] == rest[0] }.prefix(1)
        return true
    }

    private static func withoutFillers(_ words: [String]) -> [String] {
        var out: [String] = []
        var rest = words[...]
        while let word = rest.first {
            if let n = SpokenCorrection.prefix(SpokenCorrection.fillers, rest) { rest = rest.dropFirst(n) } else { out.append(word); rest = rest.dropFirst() }
        }
        return out
    }

    private static func find(_ words: [String], in text: [String], over before: Set<Int>) -> [Int]? {
        var wanted = withoutFillers(words)
        for n in 1...4 where wanted.count >= 2 * n && Array(wanted[0..<n]) == Array(wanted[n..<(2 * n)]) && (n > 1 || stutters.contains(wanted[0]) || wanted[0].first!.isASCII) { wanted.removeFirst(n) }
        wanted = Array(wanted.prefix(8))
        guard !wanted.isEmpty else { return nil }
        return text.indices.reversed().lazy.compactMap { start -> [Int]? in
            var i = start, places: [Int] = []
            while i < text.count, places.count < wanted.count {
                if text[i] == wanted[places.count] {
                    places.append(i)
                    i += 1
                } else if !places.isEmpty, before.contains(i) {
                    i += 1
                } else if !places.isEmpty, let n = SpokenCorrection.prefix(SpokenCorrection.fillers, text[i...]) {
                    i += n
                } else { return nil }
            }
            return places.count == wanted.count ? places : nil
        }.first
    }

    private static func isHomophone(_ a: String, _ b: String) -> Bool {
        homophones.contains { $0.contains(a) && $0.contains(b) }
    }

    static func align(_ a: [String], _ b: [String]) -> [Int?] {
        var table = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var partner = [Int?](repeating: nil, count: a.count)
        var i = 0, j = 0
        while i < a.count, j < b.count {
            if table[i + 1][j] == table[i][j] { i += 1 } else if a[i] == b[j] { partner[i] = j; i += 1; j += 1 } else { j += 1 }
        }
        return partner
    }
}
