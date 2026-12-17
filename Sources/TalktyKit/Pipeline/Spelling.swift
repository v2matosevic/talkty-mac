import Foundation

/// Only count words spoken in retained takes. A generated prompt or a previous
/// automatic correction must never cast a vote for itself.
public enum Spelling {
    public static let suggestions = ["Talkty", "Hephaestus", "Codex", "AGY", "Gemini", "Claude"]
    static let builtIns = Set(DefaultVocabulary.codingTerms.map { $0.lowercased() })
    static func distinctive(_ word: String) -> Bool {
        word.dropFirst().contains(where: \.isUppercase) && word.contains(where: \.isLowercase)
    }

    static let command = try! NSRegularExpression(
        pattern: #"(?im)^\s*(?:git|cd|ls|pwd|npm|npx|pnpm|yarn|dotnet|cargo|python|pip|docker|kubectl|curl|node|mkdir|grep|rg|ssh|sudo|go test)(?:\s|$)"#)

    public static func learn(_ history: [HistoryEntry]) -> [String] {
        var votes: [String: [String: Int]] = [:]
        for entry in history.prefix(50) {
            let text = entry.spoken
            guard !text.contains("`") else { continue }
            var seen = Set<String>()
            for line in text.split(whereSeparator: \.isNewline) {
                guard command.firstMatch(in: String(line), range: NSRange(location: 0, length: line.utf16.count)) == nil else { continue }
                for token in line.split(whereSeparator: \.isWhitespace) {
                    let word = token.trimmingCharacters(in: CharacterSet(charactersIn: ",.:;!?"))
                    guard (5...24).contains(word.count), word.allSatisfy(\.isLetter),
                          distinctive(word) || suggestions.contains(word),
                          word.filter(\.isUppercase).count <= 5,
                          seen.insert(word.lowercased()).inserted else { continue }
                    votes[word.lowercased(), default: [:]][word, default: 0] += 1
                    if seen.count == 12 { break }
                }
                if seen.count == 12 { break }
            }
        }
        let accepted = votes.values.compactMap { variants -> (String, Int)? in
            guard variants.count == 1, let (name, n) = variants.first,
                  n >= (distinctive(name) ? 2 : 3) else { return nil }
            return (name, n)
        }
        return accepted.sorted { a, b in
            a.1 == b.1 ? a.0 < b.0 : a.1 > b.1
        }.prefix(24).map { $0.0 }
    }

    public static func applying(_ learned: [String], to settings: AppSettings) -> AppSettings {
        guard settings.useCustomVocabulary else { return settings }
        var copy = settings
        var rules = settings.textReplacements ?? DefaultVocabulary.defaultReplacements
        var seen = Set(rules.keys.map { $0.lowercased() })
        let suppressed = Set(settings.suppressedSpellings.map { $0.lowercased() })
        func add(_ word: String, _ replacement: String) {
            if seen.insert(word.lowercased()).inserted { rules[word] = replacement }
        }
        for word in settings.customVocabulary ?? DefaultVocabulary.codingTerms {
            if distinctive(word) || suggestions.contains(word) ||
                (!builtIns.contains(word.lowercased()) && word.count >= 5 && word.first?.isUppercase == true) {
                add(word, word)
                if distinctive(word), word.first?.isUppercase == true {
                    let spaced = word.replacingOccurrences(of: #"([a-z])([A-Z])"#, with: "$1 $2", options: .regularExpression)
                    add(spaced, word)
                }
            }
        }
        if settings.learnSpelling {
            for word in learned where !suppressed.contains(word.lowercased()) { add(word, word) }
        }
        copy.textReplacements = rules
        return copy
    }
}
