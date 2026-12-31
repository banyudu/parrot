import AppKit
import Foundation

/// Subtle non-blocking system sound cues for recording lifecycle events.
enum SoundFeedback {
    enum Cue {
        case start
        case stop
        case cancel
        case learned
    }

    private static let lock = NSLock()
    private static var cache: [String: NSSound] = [:]

    static func play(_ cue: Cue, enabled: Bool) {
        guard enabled else { return }
        let (name, volume): (String, Float)
        switch cue {
        case .start:
            (name, volume) = ("Tink", 0.28)
        case .stop:
            (name, volume) = ("Pop", 0.24)
        case .cancel:
            (name, volume) = ("Bottle", 0.22)
        case .learned:
            (name, volume) = ("Glass", 0.22)
        }

        DispatchQueue.main.async {
            let sound: NSSound? = lock.withLock {
                if let existing = cache[name] {
                    return existing
                }
                if let loaded = NSSound(named: NSSound.Name(name)) {
                    cache[name] = loaded
                    return loaded
                }
                return nil
            }
            guard let copy = sound?.copy() as? NSSound else { return }
            copy.volume = volume
            copy.play()
        }
    }
}
