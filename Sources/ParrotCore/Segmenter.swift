import Foundation

/// Finds places where a long recording can be cut without splitting a word, so finished
/// parts are recognized while the user is still talking and stopping stays fast.
public struct Segmenter: Sendable {
    public var sampleRate = 16_000
    public var minSegment: TimeInterval = 12

    func minPause(after seconds: TimeInterval) -> TimeInterval {
        switch seconds {
        case ..<18: return 0.45
        case ..<26: return 0.3
        default: return 0.18
        }
    }

    public init(sampleRate: Int = 16_000, minSegment: TimeInterval = 12) {
        self.sampleRate = sampleRate
        self.minSegment = minSegment
    }

    /// Returns the sample index to cut at, or nil to keep waiting.
    public func cut(in samples: ArraySlice<Float>) -> Int? {
        let frame = sampleRate / 50  // 20 ms
        let frames = samples.count / frame
        guard Double(samples.count) / Double(sampleRate) >= minSegment, frames > 0 else { return nil }

        var energy = [Float](repeating: 0, count: frames)
        for f in 0..<frames {
            let start = samples.startIndex + f * frame
            var sum: Float = 0
            for i in start..<(start + frame) { sum += samples[i] * samples[i] }
            energy[f] = (sum / Float(frame)).squareRoot()
        }
        let sorted = energy.sorted()
        let floor = sorted[frames / 10], speech = sorted[frames * 9 / 10]
        let threshold = min(max(floor * 1.8, min(speech * 0.12, 0.02)), speech * 0.3)

        let need = Int(minPause(after: Double(samples.count) / Double(sampleRate)) * 50)
        let earliest = Int(minSegment * 50 * 0.6)
        var run = 0
        var best: Int?
        for f in 0..<frames {
            if energy[f] <= threshold {
                run += 1
                if run >= need, f - run / 2 >= earliest { best = f - run / 2 }
            } else {
                run = 0
            }
        }
        return best.map { samples.startIndex + $0 * frame }
    }

    public struct Seam: Equatable, Sendable {
        public var before: String
        public var after: String
        public var isSentenceEnd: Bool
    }

    public static func seam(after text: String, in later: String) -> Seam? {
        func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        var i = later.startIndex
        for ch in text where isWord(ch) {
            while i < later.endIndex, !isWord(later[i]) { i = later.index(after: i) }
            guard i < later.endIndex, later[i].lowercased() == ch.lowercased() else { return nil }
            i = later.index(after: i)
        }
        if i > later.startIndex, i < later.endIndex, later[i].isASCII, isWord(later[i]), later[later.index(before: i)].isASCII { return nil }
        let marks = later[i...].prefix { "，。！？、；：,.!?;:%％”’」）) ".contains($0) }
        let after = String(later[marks.endIndex...])
        if marks == "." || marks == ":", !after.isEmpty { return nil }
        let isEnd = marks.contains { "。！？!?.".contains($0) }
        return Seam(before: (later[..<i] + marks).trimmingCharacters(in: .whitespaces), after: after, isSentenceEnd: isEnd)
    }

    public static func continuing(_ text: String, like after: String) -> String {
        func first(_ s: String) -> Substring { s.prefix { $0.isASCII && ($0.isLetter || $0 == "'") } }
        let word = first(after)
        guard !word.isEmpty, first(text).lowercased() == word.lowercased() else { return text }
        return String(word) + text.dropFirst(word.count)
    }

    public static func join(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.reduce("") { out, part in
            guard let last = out.last, let first = part.first else { return out + part }
            let latin = last.isASCII && first.isASCII
            return out + (latin ? " " : "") + part
        }
    }
}

public enum Loudness {
    public static func beginsMidway(_ samples: [Float]) -> Bool {
        let first = samples.prefix(3_200)
        return first.count == 3_200 && !isQuiet(first, comparedTo: samples[...])
    }

    public static func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        return (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
    }

    public static func isQuiet(_ tail: ArraySlice<Float>, comparedTo speech: ArraySlice<Float>, strictly: Bool = false) -> Bool {
        let frame = 800  // 50 ms
        func levels(_ s: ArraySlice<Float>) -> [Float] {
            stride(from: s.startIndex, to: s.endIndex, by: frame).map { rms(s[$0..<min($0 + frame, s.endIndex)]) }
        }
        let loud = levels(speech).sorted()
        guard let peak = levels(tail).max(), !loud.isEmpty else { return true }
        let voice = loud[loud.count * 9 / 10], lull = loud.count * 3 / 100
        if peak < max(0.0015, voice * 0.1) * (strictly ? 0.5 : 1) { return true }
        guard peak < min(loud[lull] * 2, voice * 0.4) else { return false }
        let background = levels(withoutRumble(speech)[...]).sorted()[lull]
        return levels(withoutRumble(tail)[...]).max()! < background * (strictly ? 1.15 : 1.25)
    }

    private static func withoutRumble(_ samples: ArraySlice<Float>) -> [Float] {
        let keep: Float = 1 / (1 + 2 * .pi * 300 / 16_000)
        var last = samples.first ?? 0, once: Float = 0, twice: Float = 0
        return samples.map { sample in
            let before = once
            once = keep * (once + sample - last)
            twice = keep * (twice + once - before)
            last = sample
            return twice
        }
    }

    public static func hasGoneQuiet(_ samples: [Float]) -> Bool {
        let end = samples.count - 4_000
        return end > 4_000 && isQuiet(samples[end...], comparedTo: samples[..<end]) && containsSpeech(samples)
    }

    public static func containsSpeech(_ samples: [Float], sampleRate: Int = 16_000, frames: Int = 4) -> Bool {
        let frame = sampleRate / 20
        guard samples.count > frame else { return false }
        let levels = stride(from: 0, to: samples.count - frame, by: frame).map { rms(samples[$0..<($0 + frame)]) }
        guard levels.count >= 4 else { return false }
        let background = levels.sorted()[levels.count / 10]
        return levels.filter { $0 > 0.0025 || $0 > max(0.001, 4 * background) }.count >= min(frames, (levels.count + 19) / 20)
    }
}
