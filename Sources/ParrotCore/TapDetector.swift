import Foundation

/// Turns raw modifier-key events into dictation commands while rejecting shortcut chords
/// such as Cmd+C, Cmd+V, or Ctrl+click.
///
/// Modes:
/// - `smart` (hybrid tap-toggle + push-to-talk):
///   - With `startsWithOneTap == true`: tap cleanly to start, or hold >= `holdStart` to start
///     and release (>= `holdThreshold`) to finish. While recording, one clean tap finishes.
///   - With `startsWithOneTap == false`: tap twice quickly to start; holding the second press
///     turns it into push-to-talk. While recording, one clean tap finishes.
/// - `toggle`: clean tap starts, clean tap finishes (holding never auto-finishes).
/// - `hold`: press and hold (after `holdStart` clean delay) starts; release finishes.
public struct TapDetector: Sendable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        case smart
        case toggle
        case hold
    }

    public enum Input: Sendable, Equatable {
        case down          // the trigger modifier went down, alone
        case up            // the trigger modifier was released
        case held          // still down after `holdStart`
        case interference  // any other key, modifier, or mouse button
    }

    public enum Action: Sendable, Equatable {
        case start
        case finish
        /// What this press just started was actually a shortcut chord; roll back cleanly.
        case takeBack
        /// Explicit cancel (Esc).
        case cancel
    }

    public var mode: Mode = .smart
    /// Whether a single press starts (vs double tap). Automatically disabled under secure input.
    public var startsWithOneTap: Bool = true
    /// Delay before a single-press hold starts recording, so Cmd+C / Cmd+V never starts.
    public static let holdStart: TimeInterval = 0.25
    /// How long after single-tap start another key still counts as shortcut regret.
    public var maxRegret: TimeInterval = 1.0

    /// Longest press that still counts as a tap.
    public var maxTapDuration: TimeInterval = 0.35
    /// Longest press that still counts as a finish tap while recording.
    public var maxFinishDuration: TimeInterval = 0.8
    /// Longest gap between two taps in double-tap mode.
    public var maxGap: TimeInterval = 0.35
    /// Holding at least this long in `smart` mode turns the press into push-to-talk.
    public var holdThreshold: TimeInterval = 0.5
    /// Cooldown after a finish tap so an accidental double-tap does not restart.
    public var cooldown: TimeInterval = 0.6

    private var downAt: TimeInterval?
    private var pressIsClean = false
    private var lastTapAt: TimeInterval?
    private var startedByThisPress = false
    private var pressedWhileRecording = false
    private var ignoreUntil: TimeInterval = -.infinity

    public init(mode: Mode = .smart, startsWithOneTap: Bool = true) {
        self.mode = mode
        self.startsWithOneTap = startsWithOneTap
    }

    public mutating func reset() {
        downAt = nil
        pressIsClean = false
        lastTapAt = nil
        startedByThisPress = false
        pressedWhileRecording = false
        ignoreUntil = -.infinity
    }

    public mutating func handle(_ input: Input, at time: TimeInterval, isRecording: Bool) -> Action? {
        switch input {
        case .down:
            guard time >= ignoreUntil else { return nil }
            downAt = time
            pressIsClean = true
            pressedWhileRecording = isRecording
            if !startsWithOneTap, !isRecording, let last = lastTapAt, time - last <= maxGap {
                lastTapAt = nil
                startedByThisPress = true
                return .start
            }
            lastTapAt = nil
            startedByThisPress = false
            return nil

        case .held:
            guard startsWithOneTap, mode != .toggle,
                  let downAt, time - downAt >= Self.holdStart - 0.01,
                  pressIsClean, !startedByThisPress, !pressedWhileRecording, !isRecording
            else { return nil }
            startedByThisPress = true
            return .start

        case .up:
            guard let down = downAt else { return nil }
            let held = time - down
            let clean = pressIsClean
            let started = startedByThisPress
            downAt = nil
            startedByThisPress = false

            if mode == .hold {
                guard started, isRecording else { return nil }
                return .finish
            }

            if started {
                guard mode == .smart, clean, held >= holdThreshold, isRecording else {
                    if startsWithOneTap { ignoreUntil = time + maxGap }
                    return nil
                }
                return .finish
            }

            guard clean, held <= (isRecording ? maxFinishDuration : maxTapDuration) else { return nil }
            if isRecording {
                ignoreUntil = time + cooldown
                return .finish
            }
            if startsWithOneTap {
                guard !pressedWhileRecording else { return nil }
                // Double-tapping out of habit starts once rather than stopping immediately.
                ignoreUntil = time + maxGap
                return .start
            }
            lastTapAt = time
            return nil

        case .interference:
            lastTapAt = nil
            guard let downAt else { return nil }
            // Push-to-talk already in progress; touching a key should not discard speech.
            if startedByThisPress, time - downAt >= (startsWithOneTap ? maxRegret : holdThreshold) { return nil }
            let wasClean = pressIsClean
            pressIsClean = false
            // e.g. Cmd, Cmd+C: roll back the accidental trigger.
            return startedByThisPress && wasClean ? .takeBack : nil
        }
    }
}
