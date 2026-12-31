import Foundation

/// Isolates the user-edited version of a recently inserted dictation inside a larger text field,
/// enabling automatic post-paste correction learning.
public enum EditDiff {
    /// Given the text `inserted` by Parrot, the field's full text right after insertion (`beforeValue`),
    /// and the field's full text after the user finished editing (`afterValue`), returns the edited
    /// replacement for `inserted` — or `nil` if the user made unrelated edits elsewhere or cleared the field.
    public static func extractEditedSegment(
        inserted: String,
        beforeValue: String,
        afterValue: String
    ) -> String? {
        let trimmedInserted = inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInserted.isEmpty, beforeValue != afterValue, !afterValue.isEmpty else {
            return nil
        }
        guard let insertedRange = beforeValue.range(of: inserted, options: .backwards) else {
            return nil
        }

        let prefix = String(beforeValue[..<insertedRange.lowerBound])
        let suffix = String(beforeValue[insertedRange.upperBound...])

        // Verify the surrounding text outside the inserted span stayed intact.
        guard afterValue.hasPrefix(prefix), afterValue.hasSuffix(suffix) else {
            return nil
        }
        let prefixCount = prefix.count
        let suffixCount = suffix.count
        guard afterValue.count >= prefixCount + suffixCount else {
            return nil
        }

        let start = afterValue.index(afterValue.startIndex, offsetBy: prefixCount)
        let end = afterValue.index(afterValue.endIndex, offsetBy: -suffixCount)
        guard start < end else { return nil }

        let edited = String(afterValue[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !edited.isEmpty, edited != trimmedInserted else { return nil }

        // Guard against the user deleting the dictation and typing an unrelated long essay.
        let maxGrowth = max(32, trimmedInserted.count)
        guard abs(edited.count - trimmedInserted.count) <= maxGrowth else { return nil }

        return edited
    }
}
