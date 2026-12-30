import Foundation
import XCTest
@testable import Parrot

final class HuggingFaceModelStoreTests: XCTestCase {
    func testIncompleteShardedSnapshotIsNotLoaded() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("{}".utf8).write(to: directory.appendingPathComponent("config.json"))
        try Data(#"{"weight_map":{"a":"model-1.safetensors","b":"model-2.safetensors"}}"#.utf8)
            .write(to: directory.appendingPathComponent("model.safetensors.index.json"))
        try Data([1]).write(to: directory.appendingPathComponent("model-1.safetensors"))
        XCTAssertFalse(HuggingFaceModelStore.isComplete(directory, requiredFiles: ["config.json"]))
        try Data().write(to: directory.appendingPathComponent("model-2.safetensors"))
        XCTAssertFalse(HuggingFaceModelStore.isComplete(directory, requiredFiles: ["config.json"]))
        try Data([2]).write(to: directory.appendingPathComponent("model-2.safetensors"))
        XCTAssertTrue(HuggingFaceModelStore.isComplete(directory, requiredFiles: ["config.json"]))
        XCTAssertFalse(HuggingFaceModelStore.isComplete(directory, requiredFiles: ["config.json", "tokenizer_config.json"]))
    }

    func testSnapshotReusesBlobSymlinks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let snapshot = directory.appendingPathComponent("snapshots/revision")
        let blob = directory.appendingPathComponent("blobs/weight")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: blob.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("{}".utf8).write(to: snapshot.appendingPathComponent("config.json"))
        try Data([1]).write(to: blob)
        try FileManager.default.createSymbolicLink(
            atPath: snapshot.appendingPathComponent("model.safetensors").path,
            withDestinationPath: "../../blobs/weight"
        )
        XCTAssertTrue(HuggingFaceModelStore.isComplete(snapshot, requiredFiles: ["config.json"]))
        try FileManager.default.removeItem(at: blob)
        XCTAssertFalse(HuggingFaceModelStore.isComplete(snapshot, requiredFiles: ["config.json"]))
    }
}
