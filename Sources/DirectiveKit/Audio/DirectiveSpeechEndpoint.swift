import Foundation

/// Pure pause policy. Partial recognition updates and actual voice levels both
/// extend the take. A broken clause or a hard time limit yields an editable draft.
struct DirectiveSpeechEndpoint {
    enum Decision: Equatable { case wait, finalize, review }

    private var lastActivity: Duration = .zero
    private var lastText = ""
    private var hasContinuation = false
    private var isCompoundOrNumeric = false

    mutating func heardAudio(level: Double, at time: Duration) {
        if level >= 0.20 { lastActivity = time }
    }

    mutating func heardTranscript(_ text: String, at time: Duration) {
        let words = Self.words(text)
        guard !words.isEmpty, text != lastText else { return }
        lastText = text
        hasContinuation = words.last.map(Self.connectors.contains) ?? false
        isCompoundOrNumeric = words.contains { word in
            Self.connectors.contains(word) || Self.numberWords.contains(word) || word.contains(where: \.isNumber)
        }
        lastActivity = time
    }

    func decision(at time: Duration) -> Decision {
        if time >= .seconds(50) { return .review }
        let quiet = time - lastActivity
        if lastText.isEmpty { return quiet >= .seconds(6) ? .review : .wait }
        if hasContinuation { return quiet >= .milliseconds(3_600) ? .review : .wait }
        let pause: Duration = isCompoundOrNumeric ? .milliseconds(2_400) : .milliseconds(1_800)
        return quiet >= pause ? .finalize : .wait
    }

    static func expectsContinuation(_ text: String) -> Bool {
        words(text).last.map(connectors.contains) ?? false
    }

    static func commandAfterWakePhrase(_ text: String) -> String? {
        guard let prefix = text.range(of: #"(?i)^\s*hey[\s,]+directive\b"#, options: .regularExpression) else {
            return nil
        }
        return text[prefix.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private static func words(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }

    private static let connectors: Set<Substring> = ["and", "then", "or", "before", "after", "with", "but", "to", "by", "for"]
    private static let numberWords: Set<Substring> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
        "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
        "hundred", "thousand", "million", "billion", "point", "decimal", "minus"
    ]
}
