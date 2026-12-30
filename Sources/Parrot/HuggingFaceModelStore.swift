import Foundation
import HuggingFace

/// Uses the Python-compatible Hub snapshot directly, without a second download directory.
enum HuggingFaceModelStore {
    static func directory(
        for modelId: String,
        useHFMirror: Bool,
        requiredFiles: [String] = ["config.json"]
    ) async throws -> URL {
        guard let repo = Repo.ID(rawValue: modelId) else {
            throw error("Invalid model repository: \(modelId)")
        }
        let cache = HubCache.default
        let repoDirectory = cache.repoDirectory(repo: repo, kind: .model)
        let reference = repoDirectory.appendingPathComponent("refs/main")
        if let revision = try? String(contentsOf: reference, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            revision.range(of: #"^[a-fA-F0-9]{40,64}$"#, options: .regularExpression) != nil {
            let snapshot = repoDirectory.appendingPathComponent("snapshots/\(revision)")
            if isComplete(snapshot, requiredFiles: requiredFiles) {
                return snapshot
            }
        }

        let primaryHost = useHFMirror ? "https://hf-mirror.com" : "https://huggingface.co"
        let fallbackHost = useHFMirror ? "https://huggingface.co" : "https://hf-mirror.com"
        var lastError: Error?
        for hostString in [primaryHost, fallbackHost] {
            guard let host = URL(string: hostString) else { continue }
            let client = HubClient(host: host, tokenProvider: .environment, cache: cache)
            do {
                let snapshot = try await client.downloadSnapshot(
                    of: repo,
                    matching: ["*.safetensors", "*.json", "*.txt", "*.model", "*.jinja", "*.tiktoken", "*.wav"]
                )
                if isComplete(snapshot, requiredFiles: requiredFiles) {
                    return snapshot
                }
                lastError = error("Incomplete model download: \(modelId)")
            } catch {
                NSLog("[ModelStore] Download from %@ failed for %@: %@", hostString, modelId, error.localizedDescription)
                lastError = error
            }
        }
        throw lastError ?? error("Incomplete model download: \(modelId)")
    }

    static func isComplete(_ directory: URL, requiredFiles: [String]) -> Bool {
        let manager = FileManager.default
        func hasContents(_ name: String) -> Bool {
            guard !name.hasPrefix("/"), !name.split(separator: "/").contains("..") else { return false }
            let url = directory.appendingPathComponent(name)
            guard let values = try? url.resolvingSymlinksInPath()
                .resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]) else {
                return false
            }
            return values.isRegularFile == true && (values.fileSize ?? 0) > 0
        }
        guard requiredFiles.allSatisfy(hasContents),
            let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
            (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return false }

        let index = directory.appendingPathComponent("model.safetensors.index.json")
        if manager.fileExists(atPath: index.path) {
            guard let data = try? Data(contentsOf: index),
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                let weights = json["weight_map"] as? [String: String], !weights.isEmpty else { return false }
            return Set(weights.values).allSatisfy(hasContents)
        }
        let files = (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
        let weights = files.filter { $0.hasSuffix(".safetensors") }
        return !weights.isEmpty && weights.allSatisfy(hasContents)
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "HuggingFaceModelStore", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
