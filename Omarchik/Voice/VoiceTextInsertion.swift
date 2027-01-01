import Foundation

struct VoiceTextInsertionResult: Equatable, Sendable {
    let text: String
    let selectionUTF16: NSRange
}

enum VoiceTextInsertion {
    private static let openingDelimiters: Set<Character> = ["(", "[", "{", "«", "“"]
    private static let closingPunctuation: Set<Character> = [
        ".", ",", ";", ":", "!", "?", ")", "]", "}", "»", "”"
    ]
    private static let straightQuotes: Set<Character> = ["\"", "'"]

    static func insert(
        _ transcript: String,
        into existing: String,
        selectionUTF16: NSRange
    ) -> VoiceTextInsertionResult {
        let nsExisting = existing as NSString
        let utf16Length = nsExisting.length
        let aligned = alignRange(selectionUTF16, in: nsExisting, length: utf16Length)

        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return VoiceTextInsertionResult(text: existing, selectionUTF16: aligned)
        }

        let prefix = nsExisting.substring(to: aligned.location)
        let suffix = nsExisting.substring(from: aligned.location + aligned.length)

        let leadingSpace = needsLeadingSpace(prefix: prefix, inserted: cleaned) ? " " : ""
        let trailingSpace = needsTrailingSpace(left: prefix + leadingSpace + cleaned, suffix: suffix) ? " " : ""

        let combined = prefix + leadingSpace + cleaned + trailingSpace + suffix
        let caretLocation = aligned.location + (leadingSpace as NSString).length + (cleaned as NSString).length
        return VoiceTextInsertionResult(
            text: combined,
            selectionUTF16: NSRange(location: caretLocation, length: 0)
        )
    }

    private static func alignRange(_ range: NSRange, in text: NSString, length: Int) -> NSRange {
        guard range.location != NSNotFound else {
            return NSRange(location: length, length: 0)
        }
        let rawStart = min(max(0, range.location), length)
        let clampedLength = min(max(0, range.length), length - rawStart)
        let rawEnd = rawStart + clampedLength

        if rawStart == rawEnd {
            guard rawStart > 0 && rawStart < length else {
                return NSRange(location: rawStart, length: 0)
            }
            let sequence = text.rangeOfComposedCharacterSequence(at: rawStart)
            let alignedStart = sequence.location < rawStart ? sequence.location + sequence.length : rawStart
            return NSRange(location: alignedStart, length: 0)
        }

        let alignedStart = rawStart < length ? text.rangeOfComposedCharacterSequence(at: rawStart).location : length
        let alignedEnd: Int
        if rawEnd > 0 {
            let lastSequence = text.rangeOfComposedCharacterSequence(at: rawEnd - 1)
            alignedEnd = min(length, lastSequence.location + lastSequence.length)
        } else {
            alignedEnd = 0
        }
        return NSRange(location: alignedStart, length: max(0, alignedEnd - alignedStart))
    }

    private static func needsLeadingSpace(prefix: String, inserted: String) -> Bool {
        guard let lastBefore = prefix.last, let firstInserted = inserted.first else { return false }
        if lastBefore.isWhitespace || lastBefore.isNewline { return false }
        if isOpeningContext(atEndOf: prefix) { return false }
        if closingPunctuation.contains(firstInserted) { return false }
        return true
    }

    private static func needsTrailingSpace(left: String, suffix: String) -> Bool {
        guard let firstAfter = suffix.first else { return false }
        if firstAfter.isWhitespace || firstAfter.isNewline { return false }
        if isOpeningContext(atEndOf: left) { return false }
        if isClosingContext(atStartOf: suffix) { return false }
        return true
    }

    private static func isOpeningContext(atEndOf text: String) -> Bool {
        guard let last = text.last else { return false }
        if openingDelimiters.contains(last) { return true }
        guard straightQuotes.contains(last) else { return false }
        let preceding = text.dropLast()
        guard let before = preceding.last else { return true }
        if before.isWhitespace || before.isNewline || openingDelimiters.contains(before) { return true }
        return before != last && straightQuotes.contains(before) && isOpeningContext(atEndOf: String(preceding))
    }

    private static func isClosingContext(atStartOf text: String) -> Bool {
        guard let first = text.first else { return false }
        if closingPunctuation.contains(first) { return true }
        guard straightQuotes.contains(first) else { return false }
        let remaining = text.dropFirst()
        guard let after = remaining.first else { return true }
        if after.isWhitespace || after.isNewline || closingPunctuation.contains(after) { return true }
        return after != first && straightQuotes.contains(after) && isClosingContext(atStartOf: String(remaining))
    }
}
