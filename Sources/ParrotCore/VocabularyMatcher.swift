import Foundation

/// Phonetic and fuzzy post-ASR matcher for user vocabulary terms (proper nouns, product names,
/// technical terms). Conservative by design so ordinary English words are never corrupted.
public enum VocabularyMatcher {
    public struct Match: Equatable, Sendable {
        public let heard: String
        public let target: String
        public let range: Range<String.Index>
    }

    /// Applies high-confidence vocabulary casing, joining, and phonetic/fuzzy corrections to text.
    public static func apply(
        _ vocabulary: [String],
        to text: String,
        spacing: Bool = false
    ) -> String {
        guard !vocabulary.isEmpty, !text.isEmpty else { return text }
        let matches = findCandidates(in: text, vocabulary: vocabulary)
        guard !matches.isEmpty else { return text }

        var out = ""
        var cursor = text.startIndex
        for match in matches {
            guard match.range.lowerBound >= cursor else { continue }
            out += text[cursor..<match.range.lowerBound]
            if spacing, let prev = out.last, let first = match.target.first,
               TextNormalizer.needsSpace(prev, first) {
                out += " "
            }
            out += match.target
            cursor = match.range.upperBound
            if spacing, cursor < text.endIndex,
               let last = match.target.last,
               TextNormalizer.needsSpace(last, text[cursor]) {
                out += " "
            }
        }
        out += text[cursor...]
        return out
    }

    /// Finds non-overlapping high-confidence vocabulary matches in `text`.
    public static func findCandidates(in text: String, vocabulary: [String]) -> [Match] {
        let targets = prepareTargets(vocabulary)
        guard !targets.isEmpty else { return [] }

        let spans = latinSpans(in: text)
        guard !spans.isEmpty else { return [] }

        var matches: [Match] = []
        var i = 0
        while i < spans.count {
            // Prefer 2-word spans first (e.g. "hicks field" -> "Higgsfield", "cloud code" -> "Claude Code",
            // "fal ai" -> "fal.ai", "sun ra" -> "Sunra") when separated only by whitespace/hyphen/dot.
            if i + 1 < spans.count,
               isJoinableGap(text[spans[i].range.upperBound..<spans[i + 1].range.lowerBound]) {
                let combinedRange = spans[i].range.lowerBound..<spans[i + 1].range.upperBound
                let combined = String(text[combinedRange])
                if let target = bestTarget(for: combined, wordCount: 2, targets: targets) {
                    if combined != target.canonical {
                        matches.append(Match(heard: combined, target: target.canonical, range: combinedRange))
                    }
                    i += 2
                    continue
                }
            }

            let singleRange = spans[i].range
            let single = String(text[singleRange])
            if let target = bestTarget(for: single, wordCount: 1, targets: targets) {
                if single != target.canonical {
                    matches.append(Match(heard: single, target: target.canonical, range: singleRange))
                }
            }
            i += 1
        }
        return matches
    }

    /// Returns true if `heard` is a plausible phonetic/spelling variant of `target`
    /// (used both by `VocabularyMatcher` and by `PolishGuard` to whitelist vocabulary fixes).
    public static func isPhoneticMatch(_ heard: String, _ target: String) -> Bool {
        let hCompact = compactAlphaNum(heard)
        let tCompact = compactAlphaNum(target)
        guard !hCompact.isEmpty, !tCompact.isEmpty else { return false }
        if hCompact == tCompact { return true }

        let minLen = min(hCompact.count, tCompact.count)
        let maxLen = max(hCompact.count, tCompact.count)
        guard minLen >= 4, maxLen - minLen <= 3 else { return false }

        let dist = levenshtein(hCompact, tCompact)
        if dist <= 1 && minLen >= 5 { return true }
        if dist <= 2 && minLen >= 7 { return true }

        let hVoice = voicedPhoneticKey(hCompact)
        let tVoice = voicedPhoneticKey(tCompact)
        if !hVoice.isEmpty && hVoice == tVoice && dist <= max(2, maxLen / 3) {
            return true
        }

        let hCons = consonantSkeleton(hCompact)
        let tCons = consonantSkeleton(tCompact)
        if hCons.count >= 4 && hCons == tCons && dist <= max(2, maxLen / 3) {
            return true
        }
        return false
    }

    // MARK: - Target Index

    private struct Target {
        let canonical: String
        let lower: String
        let compact: String
        let words: [String]
        let phonetic: String
        let voicedPhonetic: String
        let consonants: String
        let hasMixedCaseOrPunct: Bool
    }

    private static func prepareTargets(_ vocabulary: [String]) -> [Target] {
        var seen = Set<String>()
        var out: [Target] = []
        for raw in vocabulary {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { continue }
            let lower = trimmed.lowercased()
            guard seen.insert(lower).inserted else { continue }
            let compact = compactAlphaNum(trimmed)
            guard compact.count >= 2, compact.contains(where: \.isLetter) else { continue }
            let words = trimmed.lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
                .filter { !$0.isEmpty }
            guard !words.isEmpty, words.count <= 3 else { continue }
            let hasMixed = trimmed.contains(where: \.isUppercase) || trimmed.contains(where: { ".-_/".contains($0) })
            out.append(Target(
                canonical: trimmed,
                lower: lower,
                compact: compact,
                words: words,
                phonetic: phoneticKey(compact),
                voicedPhonetic: voicedPhoneticKey(compact),
                consonants: consonantSkeleton(compact),
                hasMixedCaseOrPunct: hasMixed
            ))
        }
        return out
    }

    private static func bestTarget(for span: String, wordCount: Int, targets: [Target]) -> Target? {
        let lower = span.lowercased()
        let compact = compactAlphaNum(span)
        guard !compact.isEmpty else { return nil }

        // 1. Exact case-insensitive / compact match (e.g., "higgsfield" -> "Higgsfield",
        // "fal ai" -> "fal.ai", "wave speed" -> "WaveSpeed").
        for target in targets {
            if target.lower == lower {
                // Only touch common lowercase English words if canonical differs AND it's not an ambiguous common word
                // unless it's multi-word or has distinctive punctuation/internal capitals (e.g. PostHog, fal.ai).
                if wordCount == 1 && commonEnglishWords.contains(lower) && !hasInternalUpperOrPunct(target.canonical) {
                    return nil
                }
                return target
            }
            if wordCount == 2 && target.compact == compact && target.compact.count >= 5 {
                return target
            }
            if wordCount == 1 && target.words.count == 1 && target.compact == compact && target.compact.count >= 4 {
                if commonEnglishWords.contains(lower) && !hasInternalUpperOrPunct(target.canonical) {
                    return nil
                }
                return target
            }
        }

        // 2. Fuzzy / phonetic matching (strictly guarded against common words).
        if wordCount == 1 {
            guard compact.count >= 5, !commonEnglishWords.contains(lower) else { return nil }
            let hPhon = phoneticKey(compact)
            let hVoiced = voicedPhoneticKey(compact)
            let hCons = consonantSkeleton(compact)

            var best: (Target, Int)?
            for target in targets where target.words.count == 1 && target.compact.count >= 5 {
                guard abs(target.compact.count - compact.count) <= 2 else { continue }
                // Require first letter to be phonetically compatible so we never cross unrelated words.
                guard compatibleInitial(compact.first!, target.compact.first!) else { continue }

                let dist = levenshtein(compact, target.compact)
                let maxDist = target.compact.count >= 7 ? 2 : 1
                let phonHit = (!hPhon.isEmpty && hPhon == target.phonetic)
                    || (!hVoiced.isEmpty && hVoiced == target.voicedPhonetic && dist <= 2)
                    || (hCons.count >= 4 && hCons == target.consonants && dist <= 2)

                if dist <= maxDist || (phonHit && dist <= max(2, target.compact.count / 3)) {
                    let penalty = dist * 2 + (phonHit ? 0 : 1)
                    if best == nil || penalty < best!.1 {
                        best = (target, penalty)
                    }
                }
            }
            return best?.0
        } else {
            // 2-word span against either a compound single-word vocab (e.g. "hicks field" -> "Higgsfield",
            // "sun ra" -> "Sunra", "mini max" -> "MiniMax") or a 2-word vocab (e.g. "cloud code" -> "Claude Code").
            let spanWords = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            guard spanWords.count == 2 else { return nil }

            // Avoid corrupting everyday two-word phrases like "one day", "run way" -> wait: "run way" is rare,
            // whereas "sun light" or "code review" are common. Require compact length >= 5.
            guard compact.count >= 5 else { return nil }

            let hVoiced = voicedPhoneticKey(compact)
            let hCons = consonantSkeleton(compact)

            var best: (Target, Int)?
            for target in targets where target.compact.count >= 5 {
                if target.words.count == 2 {
                    // Word-by-word match for 2-word vocab (e.g., "cloud code" -> "Claude Code").
                    let d0 = levenshtein(spanWords[0], target.words[0])
                    let d1 = levenshtein(spanWords[1], target.words[1])
                    let ok0 = d0 == 0 || (spanWords[0].count >= 4 && compatibleInitial(spanWords[0].first!, target.words[0].first!) && (d0 <= 1 || voicedPhoneticKey(spanWords[0]) == voicedPhoneticKey(target.words[0]) && d0 <= 2))
                    let ok1 = d1 == 0 || (spanWords[1].count >= 3 && compatibleInitial(spanWords[1].first!, target.words[1].first!) && (d1 <= 1 || voicedPhoneticKey(spanWords[1]) == voicedPhoneticKey(target.words[1]) && d1 <= 2))
                    // At least one word must match closely and total distance must be small.
                    if ok0 && ok1 && (d0 + d1) <= 3 && (d0 == 0 || d1 == 0 || d0 + d1 <= 2) {
                        let penalty = d0 + d1
                        if best == nil || penalty < best!.1 { best = (target, penalty) }
                    }
                } else if target.words.count == 1 && target.compact.count >= 6 {
                    // Joined compound match (e.g. "hicks field" -> "Higgsfield", "byte plus" -> "BytePlus").
                    guard abs(target.compact.count - compact.count) <= 2,
                          compatibleInitial(compact.first!, target.compact.first!) else { continue }
                    let dist = levenshtein(compact, target.compact)
                    let voicedHit = !hVoiced.isEmpty && hVoiced == target.voicedPhonetic
                    let consHit = hCons.count >= 4 && hCons == target.consonants
                    if (dist <= 1) || ((voicedHit || consHit) && dist <= 2) {
                        let penalty = dist * 2 + (voicedHit ? 0 : 1)
                        if best == nil || penalty < best!.1 { best = (target, penalty) }
                    }
                }
            }
            return best?.0
        }
    }

    // MARK: - Span scanning & phonetics

    private struct Span {
        let range: Range<String.Index>
    }

    private static func latinSpans(in text: String) -> [Span] {
        var spans: [Span] = []
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            guard isLatinOrDigit(c) else {
                i = text.index(after: i)
                continue
            }
            // Skip tokens preceded by path/email/scheme glue so we don't mutate URLs/paths.
            if i > text.startIndex {
                let prev = text[text.index(before: i)]
                if "/@:\\".contains(prev) {
                    while i < text.endIndex && (isLatinOrDigit(text[i]) || "._-/".contains(text[i])) {
                        i = text.index(after: i)
                    }
                    continue
                }
            }
            let start = i
            while i < text.endIndex {
                let ch = text[i]
                if isLatinOrDigit(ch) {
                    i = text.index(after: i)
                } else if ".-".contains(ch) {
                    let next = text.index(after: i)
                    if next < text.endIndex && isLatinOrDigit(text[next]) {
                        i = next
                    } else {
                        break
                    }
                } else {
                    break
                }
            }
            // Skip if immediately followed by URL/path/email glue.
            if i < text.endIndex && "/@:".contains(text[i]) {
                while i < text.endIndex && !text[i].isWhitespace {
                    i = text.index(after: i)
                }
                continue
            }
            spans.append(Span(range: start..<i))
        }
        return spans
    }

    private static func isJoinableGap(_ gap: Substring) -> Bool {
        !gap.isEmpty && gap.count <= 2 && gap.allSatisfy { $0 == " " || $0 == "-" }
    }

    private static func isLatinOrDigit(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber)
    }

    private static func hasInternalUpperOrPunct(_ s: String) -> Bool {
        if s.contains(where: { ".-_/".contains($0) }) { return true }
        if s.allSatisfy({ $0.isUppercase || $0.isNumber }) && s.count >= 2 { return true }
        return s.dropFirst().contains(where: \.isUppercase)
    }

    private static func compactAlphaNum(_ s: String) -> String {
        String(s.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
    }

    private static func compatibleInitial(_ a: Character, _ b: Character) -> Bool {
        if a == b { return true }
        let groups: [Set<Character>] = [
            ["c", "k", "q"],
            ["c", "s", "z"],
            ["f", "p", "v"],
            ["g", "j"],
            ["g", "k"],
            ["d", "t"],
            ["b", "p"],
            ["i", "y", "e"],
            ["o", "u", "a"],
        ]
        return groups.contains { $0.contains(a) && $0.contains(b) }
    }

    /// Simplified English phonetic key preserving initial letter and major consonant/vowel groups.
    static func phoneticKey(_ compact: String) -> String {
        var s = compact.lowercased()
        let replacements: [(String, String)] = [
            ("ph", "f"), ("gh", "g"), ("ck", "k"), ("ch", "x"), ("sh", "x"),
            ("zh", "j"), ("qu", "kw"), ("x", "ks"), ("ce", "se"), ("ci", "si"),
            ("cy", "sy"), ("c", "k"), ("q", "k"), ("ee", "i"), ("ea", "i"),
            ("ie", "i"), ("oo", "u"), ("ou", "u"), ("au", "o"), ("aw", "o"),
            ("y", "i"),
        ]
        for (from, to) in replacements {
            s = s.replacingOccurrences(of: from, with: to)
        }
        // Collapse consecutive duplicates and drop trailing silent 'e'.
        var out = ""
        for ch in s {
            if out.last != ch { out.append(ch) }
        }
        if out.count > 3 && out.last == "e" { out.removeLast() }
        return out
    }

    /// Voicing-tolerant phonetic skeleton (folds g/k, d/t, b/p, v/f, s/z and interior vowels).
    /// Example: "hicksfield" and "higgsfield" both map to "hksfld".
    static func voicedPhoneticKey(_ compact: String) -> String {
        let base = phoneticKey(compact)
        guard let first = base.first else { return "" }
        func fold(_ ch: Character) -> Character {
            switch ch {
            case "g": return "k"
            case "d": return "t"
            case "b": return "p"
            case "v": return "f"
            case "z": return "s"
            case "j": return "x"
            default: return ch
            }
        }
        var out = String(fold(first))
        for ch in base.dropFirst() {
            if "aeiou".contains(ch) { continue }
            let f = fold(ch)
            if out.last != f { out.append(f) }
        }
        return out
    }

    private static func consonantSkeleton(_ compact: String) -> String {
        let base = phoneticKey(compact)
        var out = ""
        for (idx, ch) in base.enumerated() {
            if idx > 0 && "aeiou".contains(ch) { continue }
            if out.last != ch { out.append(ch) }
        }
        return out
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let lhs = Array(a), rhs = Array(b)
        if lhs.isEmpty { return rhs.count }
        if rhs.isEmpty { return lhs.count }
        var prev = Array(0...rhs.count)
        var curr = Array(repeating: 0, count: rhs.count + 1)
        for i in 1...lhs.count {
            curr[0] = i
            for j in 1...rhs.count {
                let cost = lhs[i - 1] == rhs[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[rhs.count]
    }

    /// Common everyday English words that should never be fuzzily rewritten into a proper noun
    /// when appearing as a standalone word.
    private static let commonEnglishWords: Set<String> = [
        "about", "above", "after", "again", "against", "agent", "agree", "ahead", "allow", "almost",
        "alone", "along", "already", "always", "among", "amount", "another", "answer", "apple", "apply",
        "around", "arrive", "audio", "avoid", "based", "basic", "become", "before", "begin", "behind",
        "being", "below", "better", "between", "black", "blank", "block", "board", "books", "border",
        "brain", "branch", "brand", "break", "brief", "bring", "broad", "build", "built", "cache",
        "carry", "catch", "cause", "center", "chain", "chair", "change", "charge", "chart", "cheap",
        "check", "child", "choice", "choose", "claim", "class", "clean", "clear", "click", "client",
        "clock", "close", "cloud", "coach", "coast", "color", "coming", "common", "config", "copy",
        "count", "course", "cover", "craft", "crash", "create", "credit", "cross", "crowd", "daily",
        "debug", "delay", "delete", "deploy", "depth", "design", "detail", "device", "direct", "doing",
        "domain", "double", "draft", "drama", "drawn", "dream", "dress", "drink", "drive", "early",
        "earth", "editor", "effect", "either", "email", "empty", "enable", "ending", "energy", "engine",
        "enough", "ensure", "enter", "entire", "entry", "equal", "error", "event", "every", "exact",
        "exist", "expect", "export", "extra", "failed", "false", "family", "faster", "fault", "favor",
        "fetch", "field", "fifth", "fifty", "fight", "figure", "files", "final", "finish", "first",
        "fixed", "flash", "flight", "float", "floor", "focus", "folder", "follow", "force", "forget",
        "format", "former", "forum", "found", "frame", "fresh", "friend", "front", "fully", "funny",
        "future", "garden", "gather", "given", "glass", "global", "going", "grace", "grade", "grand",
        "grant", "graph", "great", "green", "ground", "group", "guard", "guess", "guest", "guide",
        "habit", "handle", "happen", "happy", "header", "health", "heard", "heart", "heavy", "hello",
        "helper", "hence", "hidden", "higher", "highly", "history", "holder", "honest", "horse", "hotel",
        "hours", "house", "human", "humor", "ideal", "image", "impact", "import", "income", "indeed",
        "index", "inform", "input", "insert", "inside", "intent", "invest", "invite", "island", "issue",
        "items", "itself", "joined", "joint", "judge", "junior", "keeps", "kernel", "killed", "kinds",
        "known", "label", "labor", "large", "larger", "laser", "later", "latest", "launch", "layer",
        "leader", "league", "learn", "lease", "least", "leave", "legal", "length", "lesson", "letter",
        "level", "light", "likely", "limit", "linear", "lines", "linked", "liquid", "listed", "listen",
        "little", "living", "loaded", "local", "locate", "locked", "logic", "login", "longer", "looked",
        "loose", "losing", "lower", "lucky", "lunch", "magic", "major", "maker", "making", "manage",
        "manner", "manual", "margin", "marked", "market", "master", "match", "matrix", "matter", "maybe",
        "meaning", "meant", "media", "medium", "member", "memory", "mental", "mentor", "merge", "merit",
        "method", "middle", "might", "minor", "minus", "minute", "mirror", "missed", "mobile", "model",
        "modern", "modify", "module", "moment", "money", "month", "moral", "mostly", "mother", "motion",
        "motor", "mount", "mouse", "mouth", "moved", "movie", "moving", "multi", "music", "mutual",
        "named", "narrow", "nation", "native", "nature", "nearby", "nearly", "needed", "needs", "nerve",
        "never", "newer", "newly", "night", "noise", "normal", "north", "noted", "notes", "notice",
        "notion", "novel", "number", "object", "obtain", "occur", "ocean", "offer", "office", "offset",
        "often", "older", "online", "opened", "option", "orange", "order", "origin", "other", "ought",
        "outer", "output", "owner", "packet", "pages", "paint", "panel", "paper", "parent", "paris",
        "parrot", "parse", "parts", "party", "passed", "paste", "patch", "paths", "pause", "peace",
        "people", "period", "permit", "person", "phase", "phone", "photo", "phrase", "picked", "piece",
        "pilot", "pitch", "place", "plain", "plane", "planet", "plant", "plate", "played", "player",
        "please", "plenty", "plugin", "pocket", "point", "policy", "polish", "popup", "portal", "posed",
        "poster", "pound", "power", "prefix", "press", "pretty", "price", "pride", "prime", "print",
        "prior", "prism", "prize", "probe", "profit", "prompt", "proof", "proper", "proud", "prove",
        "proxy", "public", "pulled", "pulse", "punch", "pupil", "purely", "purple", "pushed", "puzzle",
        "python", "query", "quest", "queue", "quick", "quiet", "quite", "quote", "radio", "raise",
        "range", "rapid", "ratio", "reach", "react", "reader", "ready", "really", "reason", "recall",
        "recent", "record", "reduce", "refer", "region", "relate", "reload", "remain", "remark", "remind",
        "remote", "remove", "render", "repair", "repeat", "reply", "report", "rescue", "reset", "resist",
        "resort", "result", "resume", "retail", "retain", "retire", "return", "reveal", "review", "revise",
        "reward", "rhythm", "rider", "right", "river", "robot", "robust", "rocket", "roman", "rough",
        "round", "route", "royal", "ruler", "runner", "rural", "safety", "salary", "sample", "saved",
        "saving", "scale", "scene", "schema", "scheme", "school", "scope", "score", "screen", "script",
        "scroll", "search", "season", "second", "secret", "sector", "secure", "seeing", "select", "seller",
        "senior", "sense", "sensor", "series", "server", "settle", "seven", "severe", "shadow", "shake",
        "shall", "shape", "share", "sharp", "sheet", "shelf", "shell", "shift", "shine", "shirt",
        "shock", "shoot", "short", "should", "shout", "shown", "shows", "sided", "sight", "signal",
        "signed", "silent", "silver", "simple", "simply", "since", "single", "sister", "sites", "sixty",
        "sized", "skill", "sleep", "slice", "slide", "slight", "slope", "slowly", "small", "smart",
        "smile", "smith", "smoke", "smooth", "social", "socket", "solar", "solid", "solve", "sorry",
        "sound", "source", "south", "space", "spare", "spark", "speak", "speed", "spend", "spent",
        "sphere", "spirit", "split", "spoke", "sport", "spread", "spring", "square", "stable", "stack",
        "staff", "stage", "stake", "stand", "start", "state", "static", "status", "stayed", "steady",
        "steam", "steel", "stick", "still", "stock", "stone", "stood", "store", "storm", "story",
        "strain", "strand", "stream", "street", "stress", "strict", "strike", "string", "strip", "stroke",
        "strong", "struck", "studio", "study", "stuff", "style", "submit", "subtle", "sudden", "suffer",
        "sugar", "suite", "summer", "summit", "super", "supply", "surely", "survey", "switch", "symbol",
        "syntax", "system", "table", "tablet", "tackle", "taking", "talent", "target", "taste", "taught",
        "teach", "teams", "teeth", "tempo", "tenant", "tender", "tennis", "terms", "tested", "thanks",
        "theft", "their", "theme", "there", "these", "thick", "thing", "think", "third", "thirty",
        "those", "though", "thread", "threat", "three", "threw", "throw", "thumb", "ticket", "tight",
        "timed", "timer", "times", "timing", "tissue", "title", "today", "toggle", "token", "tokyo",
        "topic", "total", "touch", "tough", "toward", "tower", "trace", "track", "trade", "trail",
        "train", "trait", "trash", "travel", "treat", "treaty", "trend", "trial", "tribe", "trick",
        "tried", "tries", "truck", "truly", "trunk", "trust", "truth", "trying", "tunnel", "turned",
        "twelve", "twenty", "twice", "typed", "types", "typing", "unable", "under", "undue", "union",
        "unique", "united", "units", "unless", "unlike", "unlock", "until", "update", "upload", "upper",
        "upset", "urban", "usage", "useful", "users", "using", "usual", "valid", "value", "valve",
        "vector", "vendor", "venue", "verbal", "verify", "versus", "vessel", "victim", "video", "viewed",
        "viewer", "vigor", "villa", "viral", "virus", "vision", "visit", "visual", "vital", "vivid",
        "vocal", "voice", "volume", "voted", "voter", "waited", "waiver", "waking", "walked", "walker",
        "wallet", "wanted", "warmth", "warned", "watch", "water", "wealth", "weapon", "weekly", "weight",
        "weird", "wheel", "where", "which", "while", "white", "whole", "whose", "widely", "widget",
        "width", "window", "winner", "winter", "wired", "wisdom", "within", "wizard", "woman", "women",
        "wonder", "wooden", "worker", "worlds", "worth", "would", "wound", "wright", "writer", "writes",
        "wrong", "wrote", "yield", "young", "youth", "zones",
    ]
}
