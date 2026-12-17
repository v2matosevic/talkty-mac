import Foundation

/// Post-processes Whisper output. Same steps and order as the Windows app (1.3.x):
/// 1. JoinSegments — merge fragments split by pauses, preserve real sentence breaks
/// 2. StripHallucinations — remove Whisper artifacts (non-speech tokens anywhere,
///    YouTube-style closings only at the end of the transcript)
/// 3. ApplyReplacements — case-insensitive, word-boundary vocabulary fixes
/// 4. CleanupPunctuation — false breaks, double periods, spacing, terminal period
///
/// Cleanup runs LAST so the text is normalized after any strip/replace left a gap.
public enum TextPostProcessor {

    // MARK: Compiled patterns (mirror the C# GeneratedRegex set)

    /// Non-speech tokens Whisper emits for background sound or silence. Never real
    /// speech, safe to strip anywhere.
    private static let nonSpeechTokens = try! NSRegularExpression(
        pattern: #"\s*\[(?:MUSIC|BLANK_AUDIO|SILENCE|APPLAUSE)\]\s*|\s*\((?:music|silence|applause|laughing|laughter)\)\s*|\s*♪+\s*"#,
        options: [.caseInsensitive])

    /// End-of-transcript hallucinations: Whisper auto-completes silence with YouTube-style
    /// closings. Stripped ONLY as the trailing content and only as the full phrase. A bare
    /// "Thank you", "Bye" or "subscribe" is kept, people say those. The sentence terminator
    /// before the phrase is captured so the replacement can put it back.
    private static let endOfTranscriptHallucination = try! NSRegularExpression(
        pattern: #"([.!?])?\s+(?:Thank(?:s| you)? for (?:watching|listening)|Please (?:subscribe|like(?:\s+and\s+subscribe)?)|Subscribe to (?:my|the) channel|Don'?t forget to (?:subscribe|like))\.?\s*$|^(?:Thank(?:s| you)? for (?:watching|listening)|Please (?:subscribe|like(?:\s+and\s+subscribe)?)|Subscribe to (?:my|the) channel|Don'?t forget to (?:subscribe|like))\.?\s*$"#,
        options: [.caseInsensitive])

    /// The whole transcript is a lone "you" (Whisper's classic silence hallucination).
    /// Only the entire text qualifies: "I need to call you" is real speech.
    private static let loneYou = try! NSRegularExpression(pattern: #"^\s*you[.!?]?\s*$"#, options: [.caseInsensitive])

    /// A sentence-ending period followed by a lowercase word, a false break from a pause.
    /// The first lookbehind skips the last dot of an ellipsis; the rest keep "e.g. the",
    /// "vs. the old", "etc. and" intact, deleting the dot there corrupts the abbreviation.
    private static let falseSentenceBreak = try! NSRegularExpression(
        pattern: #"(?<!\.)(?<!\be\.g)(?<!\bi\.e)(?<!\betc)(?<!\bvs)(?<!\bcf)(?<!\bapprox)(?<!\bincl)(?<!\bnpr)(?<!\btj)(?<!\bitd)\.(\s+)([a-z])"#)
    /// Leading/trailing ellipsis Whisper adds to continued segments.
    private static let segmentEllipsis = try! NSRegularExpression(pattern: #"^\s*\.{2,}\s*|\s*\.{2,}\s*$"#)
    private static let multipleSpaces = try! NSRegularExpression(pattern: #"  +"#)
    /// Exactly two periods, not part of a "..." ellipsis (both sides guarded).
    private static let doublePeriod = try! NSRegularExpression(pattern: #"(?<!\.)\.{2}(?!\.)"#)

    private static let literal = try! NSRegularExpression(
        pattern: #"(?i)\x60[^\x60]*(?:\x60|$)|(?:https?://|file://|www\.)\S+|\S*[@\\/_=]\S*|--[\w-]+|\b(?:[\w-]+\.)+[a-z0-9]{1,14}\b"#)
    private static let intentional = try! NSRegularExpression(
        pattern: #"(?i)\b(?:subtitles?|captions?|literal(?:ly)?|closing line|quote|phrase|include the words|write the words)\b"#)
    private static func contains(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    // MARK: Full pipeline

    /// Run the complete post-processing chain.
    public static func process(segments: [String],
                               replacements: [String: String] = [:]) -> String {
        let source = segments.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        if contains(Spelling.command, source) { return source }
        var text = joinSegments(segments)
        text = stripHallucinations(text)
        if !replacements.isEmpty { text = applyReplacements(text, replacements) }
        text = cleanupPunctuation(text)
        return text
    }

    // MARK: Steps

    /// Joins Whisper segments intelligently. Whisper terminates each segment with
    /// punctuation, which creates false breaks when the user paused mid-thought.
    public static func joinSegments(_ segments: [String]) -> String {
        if segments.isEmpty { return "" }
        if segments.count == 1 { return segments[0].trimmingCharacters(in: .whitespacesAndNewlines) }

        var result = ""
        for raw in segments {
            let segment = replace(segmentEllipsis, in: raw, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if segment.isEmpty { continue }

            if result.isEmpty { result = segment; continue }

            let lastChar = result.last!
            let firstChar = segment.first ?? " "

            if isSentenceEnd(lastChar) && firstChar.isUppercase {
                // Real sentence break: keep it.
                result += " " + segment
            } else if isSentenceEnd(lastChar) && firstChar.isLowercase {
                // False break from a pause: drop the terminal punctuation and merge.
                result.removeLast()
                while result.last == " " { result.removeLast() }
                result += " " + segment
            } else {
                if lastChar != " " { result += " " }
                result += segment
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cleans up punctuation artifacts: merges remaining false breaks, removes double
    /// periods, normalizes spacing, ensures terminal punctuation.
    public static func cleanupPunctuation(_ text: String) -> String {
        if text.trimmingCharacters(in: .whitespaces).isEmpty { return text }
        if contains(literal, text) || contains(Spelling.command, text) { return text }
        var result = replace(falseSentenceBreak, in: text, with: " $2")
        result = replace(doublePeriod, in: result, with: ".")
        result = replace(multipleSpaces, in: result, with: " ")
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = result.last, !isSentenceEnd(last), last != "," {
            result += "."
        }
        return result
    }

    /// Applies vocabulary replacements, case-insensitive, word-boundary aware,
    /// preserving capitalization when the matched word was capitalized.
    public static func applyReplacements(_ text: String, _ replacements: [String: String]) -> String {
        if text.trimmingCharacters(in: .whitespaces).isEmpty || replacements.isEmpty { return text }
        guard !contains(Spelling.command, text) else { return text }
        var map: [String: String] = [:]
        for key in replacements.keys.sorted() {
            let term = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !term.isEmpty { map[term] = replacements[key] }
        }
        let keys = map.keys.sorted { $0.count > $1.count }
        let alternatives = keys.map(NSRegularExpression.escapedPattern).joined(separator: "|")
        guard !keys.isEmpty, let pattern = try? NSRegularExpression(
            pattern: #"(?i)(?<![\w])(?:"# + alternatives + #")(?![\w])"#) else { return text }

        // Match against the original string once so "a -> b" never triggers
        // a second "b -> c" rule. Ignore URLs, file paths, flags and code.
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        let protected = literal.matches(in: text, range: range).map(\.range)
        let output = NSMutableString(string: text)
        for match in pattern.matches(in: text, range: range).reversed() {
            guard !protected.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { continue }
            let original = ns.substring(with: match.range)
            guard var word = map[original.lowercased()] else { continue }
            if original.first?.isUppercase == true, let first = word.first, first.isLowercase,
               !Spelling.distinctive(word) {
                word = first.uppercased() + word.dropFirst()
            }
            output.replaceCharacters(in: match.range, with: word)
        }
        return output as String
    }

    /// Strips Whisper hallucinations. Conservative by design:
    /// - non-speech tokens ([MUSIC], ♪, (laughing)) go anywhere;
    /// - YouTube-style closings ("Thanks for watching") only at the end of the transcript;
    /// - a lone "you" transcript (silence) becomes empty;
    /// - bare "Thank you", "Bye", "subscribe", trailing "you" are kept, people say those.
    public static func stripHallucinations(_ text: String) -> String {
        if text.trimmingCharacters(in: .whitespaces).isEmpty { return text }
        if contains(intentional, text) || contains(Spelling.command, text) || text.contains("`") { return text }
        var cleaned = replace(nonSpeechTokens, in: text, with: " ")
        cleaned = replace(endOfTranscriptHallucination, in: cleaned, with: "$1")
        cleaned = replace(multipleSpaces, in: cleaned, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if loneYou.firstMatch(in: cleaned, range: NSRange(location: 0, length: (cleaned as NSString).length)) != nil {
            return ""
        }
        return cleaned
    }

    // MARK: Helpers

    private static func isSentenceEnd(_ c: Character) -> Bool { c == "." || c == "!" || c == "?" }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
