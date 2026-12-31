import AVFoundation
import Foundation

/// Local-only dataset collector storing 16kHz PCM audio + transcription metadata under
/// `~/.config/parrot/samples/` for personal Qwen3-ASR LoRA fine-tuning. Never uploads anything.
enum SampleStore {
    struct Record: Codable {
        let id: String
        let audio: String
        let raw: String
        var text: String
        var verified: Bool
        let language: String
        let vocabulary: [String]
        let durationSeconds: Double
        let timestamp: String
    }

    struct Stats: Equatable {
        let total: Int
        let verified: Int
    }

    private static let queue = DispatchQueue(label: "com.parrot.samplestore", qos: .utility)

    static let directory: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/parrot/samples", isDirectory: true)
        return dir
    }()

    static let manifestURL: URL = directory.appendingPathComponent("manifest.jsonl")

    private static let monoFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    static func saveSample(
        id: UUID,
        samples: [Float],
        raw: String,
        text: String,
        language: String,
        vocabulary: [String],
        verified: Bool = false
    ) {
        guard !samples.isEmpty, samples.count >= 4_000, samples.count <= 16_000 * 60 else { return }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return }

        queue.async {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let filename = "\(id.uuidString.lowercased()).wav"
                let wavURL = directory.appendingPathComponent(filename)

                guard let buffer = AVAudioPCMBuffer(
                    pcmFormat: monoFormat,
                    frameCapacity: AVAudioFrameCount(samples.count)
                ) else { return }
                buffer.frameLength = AVAudioFrameCount(samples.count)
                _ = samples.withUnsafeBufferPointer { ptr in
                    memcpy(buffer.floatChannelData![0], ptr.baseAddress!, samples.count * MemoryLayout<Float>.size)
                }
                let file = try AVAudioFile(forWriting: wavURL, settings: monoFormat.settings)
                try file.write(from: buffer)

                let formatter = ISO8601DateFormatter()
                let record = Record(
                    id: id.uuidString.lowercased(),
                    audio: filename,
                    raw: raw,
                    text: trimmedText,
                    verified: verified,
                    language: language,
                    vocabulary: Array(vocabulary.prefix(64)),
                    durationSeconds: Double(samples.count) / 16_000.0,
                    timestamp: formatter.string(from: Date())
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                var line = try encoder.encode(record)
                line.append(0x0A)

                if FileManager.default.fileExists(atPath: manifestURL.path) {
                    let handle = try FileHandle(forWritingTo: manifestURL)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: line)
                } else {
                    try line.write(to: manifestURL, options: .atomic)
                }
            } catch {
                NSLog("[SampleStore] Failed to save sample: %@", error.localizedDescription)
            }
        }
    }

    /// Updates an existing sample's transcript and marks it verified when the user corrects it.
    static func markVerified(id: UUID, correctedText: String) {
        let targetID = id.uuidString.lowercased()
        let cleaned = correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        queue.async {
            guard let content = try? String(contentsOf: manifestURL, encoding: .utf8) else { return }
            let decoder = JSONDecoder()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]

            var updated = false
            var outLines: [String] = []
            for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let data = rawLine.data(using: .utf8),
                      var rec = try? decoder.decode(Record.self, from: data) else {
                    outLines.append(String(rawLine))
                    continue
                }
                if rec.id == targetID {
                    rec.text = cleaned
                    rec.verified = true
                    updated = true
                    if let encoded = try? encoder.encode(rec),
                       let str = String(data: encoded, encoding: .utf8) {
                        outLines.append(str)
                    }
                } else {
                    outLines.append(String(rawLine))
                }
            }
            guard updated else { return }
            let joined = outLines.joined(separator: "\n") + "\n"
            try? joined.write(to: manifestURL, atomically: true, encoding: .utf8)
        }
    }

    static func stats() -> Stats {
        queue.sync {
            guard let content = try? String(contentsOf: manifestURL, encoding: .utf8) else {
                return Stats(total: 0, verified: 0)
            }
            let decoder = JSONDecoder()
            var total = 0
            var verified = 0
            for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let data = rawLine.data(using: .utf8),
                      let rec = try? decoder.decode(Record.self, from: data) else { continue }
                total += 1
                if rec.verified { verified += 1 }
            }
            return Stats(total: total, verified: verified)
        }
    }
}
