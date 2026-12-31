import AppKit
import ApplicationServices
import Foundation
import ParrotCore

/// Watches the focused text field for ~8 seconds after Parrot inserts text.
/// If the user manually corrects a misheard word, extracts learnable `Correction` rules.
final class EditObserver {
    struct Suggestion: Equatable {
        let lessons: [Correction]
        let editedText: String
        let historyID: UUID?
    }

    private var task: Task<Void, Never>?
    private var generation = 0

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
    }

    func observe(
        inserted: String,
        raw: String,
        historyID: UUID?,
        target: FocusTarget?,
        knownCorrections: [Correction],
        vocabulary: [String],
        onSuggestion: @escaping (Suggestion) -> Void
    ) {
        cancel()
        guard let target,
              AXIsProcessTrusted(),
              !inserted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        generation += 1
        let gen = generation
        let pid = target.app.processIdentifier
        let element = target.element

        task = Task.detached(priority: .utility) { [weak self] in
            // Give the target app time to process Cmd+V before reading the baseline value.
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            guard let baseline = FocusTracker.readTextValue(of: element),
                  baseline.contains(inserted) else {
                return
            }

            var lastValue = baseline
            var lastChangeAt: Date?
            let deadline = Date().addingTimeInterval(8.0)

            while !Task.isCancelled && Date() < deadline {
                try? await Task.sleep(nanoseconds: 550_000_000)
                guard !Task.isCancelled else { return }

                let frontPID = await MainActor.run {
                    NSWorkspace.shared.frontmostApplication?.processIdentifier
                }
                if frontPID != pid { break }

                guard let current = FocusTracker.readTextValue(of: element) else { break }
                if current != lastValue {
                    lastValue = current
                    lastChangeAt = Date()
                    continue
                }

                // Wait ~1.1s of stillness after the user stops typing/editing before proposing a rule.
                if let changed = lastChangeAt, Date().timeIntervalSince(changed) >= 1.1 {
                    if let edited = EditDiff.extractEditedSegment(
                        inserted: inserted,
                        beforeValue: baseline,
                        afterValue: lastValue
                    ) {
                        let lessons = Corrections.learnable(
                            from: inserted,
                            to: edited,
                            raw: raw,
                            known: knownCorrections,
                            vocabulary: vocabulary
                        )
                        if !lessons.isEmpty {
                            let suggestion = Suggestion(
                                lessons: lessons,
                                editedText: edited,
                                historyID: historyID
                            )
                            await MainActor.run { [weak self] in
                                guard let self, self.generation == gen else { return }
                                onSuggestion(suggestion)
                            }
                        }
                    }
                    return
                }
            }

            // Final check right at deadline if the user finished editing near the 8s boundary.
            guard !Task.isCancelled, lastValue != baseline,
                  let edited = EditDiff.extractEditedSegment(
                    inserted: inserted,
                    beforeValue: baseline,
                    afterValue: lastValue
                  ) else { return }
            let lessons = Corrections.learnable(
                from: inserted,
                to: edited,
                raw: raw,
                known: knownCorrections,
                vocabulary: vocabulary
            )
            guard !lessons.isEmpty else { return }
            let suggestion = Suggestion(lessons: lessons, editedText: edited, historyID: historyID)
            await MainActor.run { [weak self] in
                guard let self, self.generation == gen else { return }
                onSuggestion(suggestion)
            }
        }
    }
}
