import Foundation
import MLX

enum ModelMemory {
    static func releaseCachedBuffers(reason: String) {
        let before = Memory.snapshot()
        Memory.clearCache()
        let after = Memory.snapshot()
        NSLog(
            "[Memory] %@ cleared MLX cache. before active=%@ cache=%@ peak=%@; after active=%@ cache=%@ peak=%@",
            reason,
            formatBytes(before.activeMemory),
            formatBytes(before.cacheMemory),
            formatBytes(before.peakMemory),
            formatBytes(after.activeMemory),
            formatBytes(after.cacheMemory),
            formatBytes(after.peakMemory)
        )
    }

    private static func formatBytes(_ bytes: Int) -> String {
        let mb = Double(bytes) / 1024.0 / 1024.0
        return String(format: "%.1f MB", mb)
    }
}
