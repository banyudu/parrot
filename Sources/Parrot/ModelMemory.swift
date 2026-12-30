import Darwin
import Foundation
import MLX

enum ModelMemory {
    static func configure() {
        // Keep reusable GPU buffers bounded; anything above is returned to macOS.
        Memory.cacheLimit = 512 << 20
    }

    static func releaseCachedBuffers(reason: String) {
        let before = Memory.snapshot()
        Memory.clearCache()
        // Break any retained random-state chain from model initialization and ask malloc to return pages.
        MLXRandom.seed(0)
        malloc_zone_pressure_relief(nil, 0)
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
