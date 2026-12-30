import Foundation

/// Guards ASR outputs against silence hallucinations: repeated token/character loops
/// and recitation of the vocabulary prompt.
public enum LoopDetector {
    /// True when the trailing tokens repeat a short pattern many times.
    public static func isLooping(_ tokens: [Int]) -> Bool {
        for period in 1...8 {
            let repeats = period == 1 ? 16 : 8
            let span = period * repeats
            guard tokens.count >= span else { continue }
            let tail = Array(tokens.suffix(span))
            if (period..<span).allSatisfy({ tail[$0] == tail[$0 - period] }) { return true }
        }
        return false
    }

    /// Collapses a hallucinated repeating tail down to a single copy.
    public static func collapseLoop(_ text: String) -> String {
        let chars = Array(text)
        for period in 1...24 {
            var count = 0
            var i = chars.count - 1
            while i - period >= 0, chars[i] == chars[i - period] {
                count += 1
                i -= 1
            }
            if count >= period * 7, count >= 12 {
                return String(chars[0..<(chars.count - count)])
            }
        }
        return text
    }

    /// On near-silence, Qwen3-ASR can recite its own context vocabulary prompt.
    public static func isVocabularyEcho(_ text: String, vocabulary: [String]) -> Bool {
        let cleaned = vocabulary.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard cleaned.count >= 3 else { return false }
        let prefix = cleaned.prefix(3).joined(separator: ", ")
        return text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(prefix)
    }
}
