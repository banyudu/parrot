import Foundation

/// Extracts high-signal domain terms (proper nouns, technical identifiers, product names)
/// from the active window title, app name, and text near the caret for dynamic ASR biasing.
public enum ContextTerms {
    /// Slices text around a UTF-16 cursor offset without copying huge editor buffers.
    public static func extractNearby(
        fullText: String,
        cursorUTF16Offset: Int?,
        radius: Int = 300
    ) -> String {
        guard !fullText.isEmpty else { return "" }
        let utf16 = fullText.utf16
        let total = utf16.count
        guard total > radius * 2 else { return fullText }

        let center = max(0, min(cursorUTF16Offset ?? total, total))
        let lower = max(0, center - radius)
        let upper = min(total, center + radius)

        let startIdx = utf16.index(utf16.startIndex, offsetBy: lower)
        let endIdx = utf16.index(utf16.startIndex, offsetBy: upper)
        let safeStart = String.Index(startIdx, within: fullText) ?? fullText.startIndex
        let safeEnd = String.Index(endIdx, within: fullText) ?? fullText.endIndex
        guard safeStart <= safeEnd else { return "" }
        return String(fullText[safeStart..<safeEnd])
    }

    /// Extracts candidate biasing terms from the active application context.
    public static func extract(
        appName: String? = nil,
        windowTitle: String? = nil,
        nearbyText: String? = nil,
        limit: Int = 20
    ) -> [String] {
        guard limit > 0 else { return [] }
        var scores: [String: (canonical: String, score: Int)] = [:]

        func record(_ raw: String, weight: Int) {
            let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r.,;:!?()[]{}<>\"'`~|/\\"))
            guard isValidCandidate(cleaned) else { return }
            let key = cleaned.lowercased()
            if let existing = scores[key] {
                // Prefer cased / CamelCase canonical forms over all-lowercase forms.
                let bestCanonical = hasInterestingCase(cleaned) && !hasInterestingCase(existing.canonical)
                    ? cleaned
                    : existing.canonical
                scores[key] = (bestCanonical, existing.score + weight)
            } else {
                scores[key] = (cleaned, weight)
            }
        }

        if let appName, !appName.isEmpty, !genericApps.contains(appName.lowercased()) {
            let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidCandidate(trimmed) {
                record(trimmed, weight: 4)
            }
        }

        if let windowTitle, !windowTitle.isEmpty {
            for token in scanLatinTerms(in: windowTitle) {
                record(token, weight: 3)
            }
        }

        if let nearbyText, !nearbyText.isEmpty {
            for token in scanLatinTerms(in: nearbyText) {
                record(token, weight: 2)
            }
        }

        return scores.values
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                let lhsInteresting = hasInterestingCase($0.canonical)
                let rhsInteresting = hasInterestingCase($1.canonical)
                if lhsInteresting != rhsInteresting { return lhsInteresting }
                return $0.canonical.count > $1.canonical.count
            }
            .prefix(limit)
            .map(\.canonical)
    }

    /// Merges dynamic context terms ahead of static user vocabulary, deduplicating case-insensitively
    /// and capping total length so ASR prompt prefill stays fast and focused.
    public static func mergeContext(
        dynamic: [String],
        staticVocabulary: [String],
        maxTotal: Int = 85
    ) -> [String] {
        guard maxTotal > 0 else { return [] }
        var seen = Set<String>()
        var merged: [String] = []
        merged.reserveCapacity(min(maxTotal, dynamic.count + staticVocabulary.count))

        for term in dynamic + staticVocabulary {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            merged.append(trimmed)
            if merged.count >= maxTotal { break }
        }
        return merged
    }

    // MARK: - Internals

    private static let termRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z][A-Za-z0-9]*(?:[._\-][A-Za-z0-9]+)*"#
    )

    private static func scanLatinTerms(in text: String) -> [String] {
        let ns = text as NSString
        let matches = termRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var out: [String] = []
        out.reserveCapacity(matches.count)

        for match in matches {
            let raw = ns.substring(with: match.range)
            // Skip URLs or long file paths that snuck through.
            if raw.contains(".") {
                let parts = raw.split(separator: ".")
                if let last = parts.last, ignoredExtensions.contains(last.lowercased()) {
                    // Keep the stem if it's a meaningful identifier (e.g., FocusTracker.swift -> FocusTracker).
                    if let stem = parts.first, stem.count >= 3 {
                        out.append(String(stem))
                    }
                    continue
                }
            }
            out.append(raw)
        }
        return out
    }

    private static func isValidCandidate(_ term: String) -> Bool {
        guard term.count >= 3, term.count <= 32 else { return false }
        // Must contain at least one ASCII letter.
        guard term.contains(where: { $0.isASCII && $0.isLetter }) else { return false }
        let lower = term.lowercased()
        if stopwords.contains(lower) { return false }
        // Skip pure hex hashes (e.g., git SHAs, UUID segments).
        if term.count >= 7, lower.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) {
            return false
        }
        // Skip overly noisy snake_case or dotted chains with many segments.
        if term.filter({ $0 == "_" || $0 == "." || $0 == "-" }).count > 2 {
            return false
        }
        // For plain lowercase words, require either length >= 5 or mixed/special signal so we don't inject noise.
        if !hasInterestingCase(term) && !term.contains(where: { $0.isNumber || "._-".contains($0) }) {
            return term.count >= 5
        }
        return true
    }

    private static func hasInterestingCase(_ s: String) -> Bool {
        let hasUpper = s.contains(where: \.isUppercase)
        guard hasUpper else { return false }
        let hasLower = s.contains(where: \.isLowercase)
        // CamelCase, PascalCase, or short ACRONYM (<= 6 chars)
        return hasLower || s.count <= 6
    }

    private static let genericApps: Set<String> = [
        "finder", "safari", "google chrome", "chrome", "arc", "firefox", "brave browser",
        "notes", "messages", "mail", "preview", "textedit", "terminal", "system settings",
        "activity monitor", "calendar", "reminders", "music", "photos",
    ]

    private static let ignoredExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rs", "go", "rb", "java",
        "kt", "c", "cc", "cpp", "h", "hpp", "m", "mm", "json", "yaml", "yml", "toml",
        "md", "txt", "html", "css", "scss", "sql", "sh", "zsh", "bash", "png", "jpg",
        "jpeg", "gif", "webp", "svg", "pdf", "dmg", "zip", "tar", "gz", "log", "lock",
        "env", "plist", "xcodeproj", "xcworkspace", "com", "org", "net", "cn",
    ]

    private static let stopwords: Set<String> = [
        "the", "and", "for", "that", "this", "with", "from", "your", "have", "are", "was",
        "were", "will", "would", "could", "should", "about", "there", "their", "they",
        "what", "when", "where", "which", "while", "been", "being", "into", "onto", "over",
        "under", "after", "before", "between", "through", "during", "without", "within",
        "http", "https", "www", "localhost", "index", "main", "master", "HEAD", "origin",
        "true", "false", "null", "none", "undefined", "return", "const", "let", "var",
        "func", "function", "class", "struct", "enum", "import", "export", "default",
        "public", "private", "internal", "static", "final", "async", "await", "throw",
        "throws", "catch", "guard", "switch", "case", "break", "continue", "else", "then",
        "string", "number", "boolean", "object", "array", "error", "result", "value",
        "data", "config", "settings", "options", "params", "props", "state", "context",
        "window", "document", "untitled", "search", "inbox", "draft", "reply", "thread",
        "channel", "message", "messages", "general", "random", "history", "files", "edit",
        "view", "help", "file", "save", "open", "close", "cancel", "submit", "update",
        "delete", "remove", "create", "build", "test", "tests", "check", "status", "users",
        "desktop", "documents", "downloads", "applications", "library", "home", "work",
        "today", "tomorrow", "yesterday", "please", "thanks", "hello", "sorry", "maybe",
        "really", "actually", "just", "very", "also", "more", "most", "some", "many",
        "other", "another", "first", "second", "third", "still", "already", "always",
        "never", "often", "sometimes", "here", "there", "every", "everything", "nothing",
        "something", "anything", "someone", "anyone", "everyone", "because", "though",
        "although", "however", "therefore", "instead", "rather", "either", "neither",
    ]
}
