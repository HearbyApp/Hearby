import Foundation

/// Picks the sound of words spelled one way and said two ways, before Kokoro
/// sees them.
///
/// Kokoro's English lexicon has one entry per spelling, and "read" is only
/// "reed". Where the grammar shows the past tense ("it was read", "I've read
/// it", "Hearby read the status") the word is respelled "red", which the
/// lexicon has with the right vowel. The display never sees this: it happens
/// on the way into the voice, like NumberSpeller.
///
/// Only clear signals switch it. Anything ambiguous ("I read the news",
/// which works either way) keeps "reed", the more common reading.
enum Homographs {

    static func respell(_ text: String) -> String {
        let ns = text as NSString
        let matches = readWord.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var out = text
        // Back to front, so earlier ranges stay valid.
        for match in matches.reversed() {
            let range = match.range
            let before = words(in: ns.substring(to: range.location), last: 4)
            let after = words(in: ns.substring(from: range.location + range.length), first: 1)
            let sentence = sentenceAround(range, in: ns)
            guard isPastRead(before: before, next: after.first, sentence: sentence) else { continue }
            let original = ns.substring(with: range)
            let replacement = original == original.uppercased() && original.count > 1 ? "RED"
                : original.first?.isUppercase == true ? "Red" : "red"
            out = (out as NSString).replacingCharacters(in: range, with: replacement)
        }
        return out
    }

    /// `before` holds the words leading up to "read", nearest last, lowercased
    /// except that a capitalized word keeps a marker so names can be told
    /// apart from sentence starts.
    private static func isPastRead(before: [Word], next: String?, sentence: String) -> Bool {
        // Skip adverbs between the helper verb and "read": "has already read".
        var index = before.count - 1
        var skipped = 0
        while index >= 0, adverbs.contains(before[index].lower), skipped < 2 {
            index -= 1
            skipped += 1
        }
        guard index >= 0 else { return false }
        let w1 = before[index]
        let w0 = index > 0 ? before[index - 1].lower : nil

        // "was read", "has read", "gets read", "I've read", "it's read".
        if passiveOrPerfect.contains(w1.lower) || w1.lower.hasSuffix("'ve") || pronounIs.contains(w1.lower) {
            return true
        }
        guard skipped == 0 else { return false }

        // "it read the file": present tense would be "it reads". Not after
        // a helper that wants the base form ("can it read", "let it read",
        // "make it read better").
        if thirdPerson.contains(w1.lower) {
            return !(w0.map(baseFormBefore.contains) ?? false)
        }

        // "Hearby read the status", "the app read it": one thing doing the
        // reading, followed by what it read.
        if let next, objects.contains(next) {
            // A sentence that starts "Please read the…" or "Carefully read
            // the…" is an instruction; "Hearby read the…" is a name.
            if w1.isCapitalized, w1.lower != "i", !functionWords.contains(w1.lower),
               !(w1.startsSentence && w1.lower.hasSuffix("ly"))
            {
                return true
            }
            if let w0, determiners.contains(w0), !w1.lower.hasSuffix("s"), !functionWords.contains(w1.lower) {
                return true
            }
        }

        // "I read it yesterday".
        if subjects.contains(w1.lower) {
            let lowered = sentence.lowercased()
            return pastMarkers.contains { lowered.range(of: $0, options: .regularExpression) != nil }
        }
        return false
    }

    // MARK: - Words

    private struct Word {
        let lower: String
        let isCapitalized: Bool
        let startsSentence: Bool
    }

    private static func words(in text: String, last count: Int) -> [Word] {
        let ns = text as NSString
        let found = word.matches(in: text, range: NSRange(location: 0, length: ns.length)).suffix(count)
        return found.map { match in
            let raw = ns.substring(with: match.range).replacingOccurrences(of: "’", with: "'")
            let lead = ns.substring(to: match.range.location)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return Word(
                lower: raw.lowercased(),
                isCapitalized: raw.first?.isUppercase == true,
                startsSentence: lead.isEmpty || ".!?:\n".contains(lead.last!))
        }
    }

    private static func words(in text: String, first count: Int) -> [String] {
        let ns = text as NSString
        return word.matches(in: text, range: NSRange(location: 0, length: ns.length)).prefix(count)
            .map { ns.substring(with: $0.range).lowercased() }
    }

    private static func sentenceAround(_ range: NSRange, in ns: NSString) -> String {
        let head = ns.substring(to: range.location)
        let tail = ns.substring(from: range.location)
        let start = head.lastIndex(where: { ".!?\n".contains($0) }).map { head.index(after: $0) } ?? head.startIndex
        let end = tail.firstIndex(where: { ".!?\n".contains($0) }) ?? tail.endIndex
        return String(head[start...]) + String(tail[..<end])
    }

    /// "read" as a whole word: not "reader", "already", "read-only" or "re-read".
    private static let readWord = try! NSRegularExpression(
        pattern: #"(?<![\p{L}'’\-])read(?![\p{L}'’\-])"#, options: [.caseInsensitive])
    private static let word = try! NSRegularExpression(pattern: #"[\p{L}][\p{L}'’]*"#)

    private static let passiveOrPerfect: Set<String> = [
        "is", "are", "was", "were", "be", "been", "being", "am",
        "isn't", "aren't", "wasn't", "weren't",
        "have", "has", "had", "having", "haven't", "hasn't", "hadn't",
        "get", "gets", "got", "gotten", "getting",
    ]
    /// Contractions of "is" or "has". Not "let's", and not possessives.
    private static let pronounIs: Set<String> = [
        "it's", "that's", "he's", "she's", "what's", "who's", "there's", "here's",
        "everything's", "nothing's", "something's",
    ]
    private static let adverbs: Set<String> = [
        "just", "already", "never", "not", "also", "all", "once", "ever", "recently",
        "actually", "only", "finally", "now", "previously", "carefully", "fully",
        "partly", "correctly", "aloud", "first", "since", "both",
    ]
    private static let thirdPerson: Set<String> = ["he", "she", "it"]
    private static let subjects: Set<String> = ["i", "you", "we", "they"]
    private static let baseFormBefore: Set<String> = [
        "do", "does", "did", "don't", "doesn't", "didn't", "can", "could", "will", "would",
        "shall", "should", "may", "might", "must", "can't", "couldn't", "won't", "wouldn't",
        "shouldn't", "to", "let", "lets", "make", "makes", "made", "help", "helps", "see",
        "watch", "hear", "have", "had",
    ]
    private static let objects: Set<String> = [
        "the", "a", "an", "it", "this", "that", "these", "those", "my", "your", "his", "her",
        "its", "our", "their", "them", "him", "me", "us", "through", "out", "back", "everything",
        "nothing", "something", "all", "both", "from", "aloud", "every", "each", "some", "any",
        "most", "half", "several", "many", "one", "two", "three", "no", "another", "over",
    ]
    private static let determiners: Set<String> = [
        "the", "a", "an", "this", "that", "my", "your", "our", "their", "his", "her", "its",
    ]
    private static let functionWords: Set<String> = [
        "please", "to", "and", "or", "then", "also", "can", "will", "should", "must", "lets",
        "let's", "you", "we", "they", "not", "just", "only", "always", "never", "now", "first",
        "would", "could", "might", "may", "do", "does", "did", "here", "there", "easy",
        "hard", "good", "great", "quick", "fast", "slow", "how", "when", "why",
        "go", "so", "but", "if", "once", "still", "again", "try", "next",
    ]
    private static let pastMarkers = [
        #"\byesterday\b"#, #"\bearlier\b"#, #"\bago\b"#, #"\blast (night|week|month|year|time)\b"#,
        #"\bbefore\b"#, #"\bthis morning\b"#,
    ]
}
