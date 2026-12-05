import Foundation

/// Post-generation guard for visible output failures: junk punctuation runs ("....", "$$$$"),
/// mid-word splices that misspell the joined word ("gre" + "atful"), and correctable misspellings
/// in the first generated word. Showing nothing beats presenting any of these as an insertion.
///
/// The guards separate malformed text from uncertain but potentially useful vocabulary:
///
/// - **Junk run**: a run of four or more identical punctuation/symbol characters inside the
///   completion, unless the run merely extends an identical run the user already has at the caret
///   (continuing an existing `----` divider is legitimate).
/// - **Seam misspelling**: in the mid-word case (caret inside a word, completion starts with word
///   characters), actionable misspellings of the joined word are rejected; unknown vocabulary stays eligible.
/// - **Leading-word misspelling**: when the completion starts a new word, the first generated word
///   is checked only when the caller can both identify it as a typo and offer a correction. This is
///   deliberately narrower than dictionary membership so names, jargon, and model vocabulary still
///   pass through when the native checker has no actionable fix.
///
/// Capitalized and unknown joins can remain visible as word endings without endorsing a whole
/// phrase. Code-like tokens and scripts without space-delimited words retain their normal path.
/// The same presentation decision runs for streamed, final, and cached candidates.
///
/// Two narrow additions close holes the capitalized and code-like exemptions leave open, each gated
/// on positive evidence that the writer was typing a real word rather than a name or a token:
///
/// - **Sentence-initial capital**: a word capitalized only because it starts a sentence is not a
///   name. A complete `Unfortun` + `atelly` is suppressed when the checker's own correction begins
///   with the letters the writer typed (`Unfortunately`), instead of being shown as a word ending.
///   A brand the checker "corrects" to something unrelated (`Supabase` -> `Superbness`) never
///   matches, so it keeps the ordinary ending-only presentation.
/// - **Digit substitution**: a single digit wedged between letters inside the continuation
///   (`congratul` + `ati0ns`, `defin` + `1tely`) is suppressed when swapping it for the letter it
///   resembles yields a known word. `covid19`, `base64`, `utf8`, and `gpt4o` never de-leet into
///   dictionary words, so they still pass.
nonisolated enum CompletionSeamGuard {
    /// One explicit spelling result keeps callers from supplying contradictory combinations such
    /// as "typo without a correction callback". The guard only needs to distinguish actionable
    /// typos from unknown-but-uncorrectable vocabulary at a leading-word boundary.
    enum SpellingAssessment: Equatable {
        case known
        case uncorrectableTypo
        case correctableTypo
    }

    enum Verdict: Equatable {
        case allow
        case junkPunctuationRun
        case seamMisspelling(word: String)
        case leadingWordMisspelling(word: String)
        case abandonedWord(word: String)
        /// Digits that would form a phone number the writer never typed (`PhoneNumberGuard`).
        case inventedNumber
    }

    /// Identical punctuation/symbol characters in a row that count as junk when freshly introduced.
    private static let junkRunLength = 4

    /// Joined seam words shorter than this are too ambiguous to judge ("a" + "t").
    private static let minimumSeamWordLength = 4

    /// The spelling assessment is injected so the pure rule stays testable and the caller picks the
    /// backend. A single result describes the whole invariant: mid-word seams reject actionable typos,
    /// while newly generated words reject only correctable typos.
    private static func basicVerdict(
        precedingText: String,
        completion: String,
        spellingAssessment: (String) -> SpellingAssessment
    ) -> Verdict {
        if introducesJunkPunctuationRun(precedingText: precedingText, completion: completion) {
            return .junkPunctuationRun
        }

        if let substituted = digitSubstitutedSeamWord(
            precedingText: precedingText,
            completion: completion,
            spellingAssessment: spellingAssessment
        ) {
            return .seamMisspelling(word: substituted)
        }

        if let seamWord = misspellingCandidateSeamWord(
            precedingText: precedingText,
            completion: completion
        ), spellingAssessment(seamWord) == .correctableTypo {
            return .seamMisspelling(word: seamWord)
        }

        if case let .candidate(leadingWord, _) = leadingWordProbe(
            precedingText: precedingText,
            completion: completion
        ), spellingAssessment(leadingWord) == .correctableTypo {
            return .leadingWordMisspelling(word: leadingWord)
        }

        return .allow
    }

    /// One decision is consumed by the streaming, final, and cached-result paths. `wordOnly`
    /// records conservative lexical evidence, not a calibrated model probability: an unknown
    /// joined word can offer its ending without endorsing the following phrase.
    enum PresentationDecision: Equatable {
        case wait
        case suppress(Verdict)
        case show(text: String, wordOnly: Bool)
    }

    /// Streaming must not expose the first generated word until it is complete enough to assess:
    /// testing a prefix such as `ecr` would create false positives, so incomplete first words
    /// return `.wait`. The coordinator memoizes spelling by the exact assembled word, not as a
    /// blanket permission for later partials, which keeps the AppKit/XPC lookup off the hot path
    /// while changed letters are still assessed again.
    ///
    /// `corrections` supplies the checker's single-word guesses for a word. It is consulted only
    /// for the sentence-initial capital rule, and its empty default leaves that rule off, so
    /// callers that cannot offer guesses keep the ending-only presentation for capitalized joins.
    static func presentation(
        precedingText: String, completion: String, isFinal: Bool,
        spellingAssessment: (String) -> SpellingAssessment,
        corrections: (String) -> [String] = { _ in [] }
    ) -> PresentationDecision {
        if introducesJunkPunctuationRun(precedingText: precedingText, completion: completion) {
            return .suppress(.junkPunctuationRun)
        }
        guard !completion.isEmpty else { return .wait }
        // Checked before `joinedPresentation`, which would otherwise show the broken ending of a
        // capitalized join. Only a complete word is judged: while the ending still runs to the end
        // of a streamed partial, `Unfortunatel` may yet become `Unfortunately`.
        if let candidate = sentenceInitialSeamWord(precedingText: precedingText, completion: completion),
           isFinal || leadingLetterRun(of: completion).count < completion.count,
           spellingAssessment(candidate.word) != .known,
           corrections(candidate.word).contains(where: { correction in
               continuesTypedHead(correction, head: candidate.head, seamWord: candidate.word)
           }) {
            return .suppress(.seamMisspelling(word: candidate.word))
        }
        let prefix = CaretWordContext.unfinishedWord(in: precedingText)
        if let prefix, let joined = joinedPresentation(prefix: prefix, completion: completion,
                                                      isFinal: isFinal, spellingAssessment: spellingAssessment) {
            return joined
        }
        if let prefix, abandons(prefix: prefix, completion: completion, spellingAssessment: spellingAssessment) {
            return .suppress(.abandonedWord(word: prefix))
        }
        if !isFinal {
            switch leadingWordProbe(precedingText: precedingText, completion: completion) {
            case .incomplete: return .wait
            case let .candidate(word, isComplete: false):
                // Same early show as a mid-word ending: a first word that is already a known
                // dictionary word need not wait a decode step to prove it ended. A trailing
                // apostrophe or hyphen (`does'`) may still join more letters, so it keeps waiting,
                // and only a known word is ever shown early; nothing is suppressed on a prefix.
                guard !CaretWordContext.isConnector(completion.last ?? " "),
                      word.count >= minimumSeamWordLength, spellingAssessment(word) == .known else { return .wait }
            case .notApplicable, .candidate: break
            }
        }
        let result = basicVerdict(precedingText: precedingText, completion: completion,
                                  spellingAssessment: spellingAssessment)
        return result == .allow ? .show(text: completion, wordOnly: false) : .suppress(result)
    }

    /// A generated boundary cannot silently abandon a fragment. Repeating that fragment as
    /// the beginning of a longer new word catches `roo` + ` room`, even when a dictionary
    /// happens to recognize `roo`. A known completed word such as `car` may still start a phrase.
    private static func abandons(
        prefix: String, completion: String, spellingAssessment: (String) -> SpellingAssessment
    ) -> Bool {
        guard completion.first?.isWhitespace == true else { return false }
        let firstWord = String(completion.drop(while: { $0.isWhitespace }).prefix(while: { $0.isLetter }))
        let repeatsFragment = firstWord.count > prefix.count
            && firstWord.lowercased().hasPrefix(prefix.lowercased())
        return repeatsFragment || spellingAssessment(prefix) == .correctableTypo
    }

    /// Examines only the lexical token touching the caret. Nil delegates code-like tokens to
    /// the ordinary continuation path; `.wait` means a natural-language word is still arriving.
    private static func joinedPresentation(
        prefix: String, completion: String, isFinal: Bool,
        spellingAssessment: (String) -> SpellingAssessment
    ) -> PresentationDecision? {
        guard let first = completion.first, first.isLetter || CaretWordContext.isConnector(first) else { return nil }
        let ending = completion.prefix(while: { $0.isLetter || CaretWordContext.isConnector($0) })
        let following = completion.dropFirst(ending.count).first
        guard following?.isNumber != true, following != "_" else { return nil }
        if !isFinal && (ending.count == completion.count || ending.last.map(CaretWordContext.isConnector) == true) {
            // The word may still be arriving. Waiting for the next token to prove it ended costs a
            // whole decode step (~15-20 ms) before anything is visible, so a stream whose word is
            // already a known dictionary word shows now; a longer word it turns into later
            // (`Monday` -> `Mondays`) only extends the ghost. Fragments and connector endings wait.
            guard ending.count == completion.count, !CaretWordContext.isConnector(ending.last ?? " "),
                  (prefix + ending).count >= minimumSeamWordLength,
                  spellingAssessment(prefix + ending) == .known else { return .wait }
        }
        let word = prefix + ending
        let assessment = spellingAssessment(word)
        if word.first?.isLowercase == true, word.count >= minimumSeamWordLength, assessment == .correctableTypo {
            // Instruction-tuned models sometimes omit the separator after a complete word:
            // `up` + `and ...` became `upand` and hid an otherwise useful prediction. Repair only
            // whole words that are BOTH known independently and whose join is a confirmed typo.
            // Valid joins (`car` + `pet`), unknown vocabulary, and contraction fragments keep
            // their original semantics. The streaming boundary check above ensures `an` cannot
            // authorize a space before the model finishes generating `and`.
            if isWholeWord(prefix), isWholeWord(ending),
               spellingAssessment(prefix) == .known,
               spellingAssessment(String(ending)) == .known {
                return .show(text: " " + completion, wordOnly: false)
            }
            return .suppress(.seamMisspelling(word: word))
        }
        // Judge the complete joined word, not how many letters the writer has typed. Once `b`
        // + `uild` is a credible word, throwing away ` a spaceship` forces another generation
        // after acceptance and makes the same phrase behave differently at `b`, `bu`, and `bui`.
        // Unknown names and vocabulary still get the conservative ending-only presentation.
        let wordOnly = assessment != .known
        return .show(text: wordOnly ? String(ending) : completion, wordOnly: wordOnly)
    }

    /// A word that separator repair may stand on its own: letters, optionally joined by internal
    /// apostrophes or hyphens. Contractions are common sentence openers (`that` + `we've ...`
    /// arrived from Apple Intelligence with no space), but a connector at either edge (`'t`,
    /// `don'`) marks a fragment of the word being spelled, so `don` + `'t` is never split.
    private static func isWholeWord<S: StringProtocol>(_ token: S) -> Bool {
        guard token.first?.isLetter == true, token.last?.isLetter == true else { return false }
        return token.allSatisfy { $0.isLetter || CaretWordContext.isConnector($0) }
    }

    // MARK: - Junk punctuation runs

    private static func introducesJunkPunctuationRun(
        precedingText: String,
        completion: String
    ) -> Bool {
        var runCharacter: Character?
        var runLength = 0
        var runStartsAtCompletionStart = false
        var index = 0

        for character in completion {
            if character == runCharacter {
                runLength += 1
            } else {
                runCharacter = character
                runLength = 1
                runStartsAtCompletionStart = index == 0
            }
            index += 1

            guard runLength >= junkRunLength,
                  let current = runCharacter,
                  current.isPunctuation || current.isSymbol
            else { continue }

            // A run flush against the seam that continues a run of the same character the user
            // already has at the caret is an existing divider being extended, not fresh junk.
            // It must be a real preceding run (two or more): a sentence that merely ends in "."
            // must not exempt "...." from the completion.
            if runStartsAtCompletionStart, trailingRunLength(of: precedingText, character: current) >= 2 {
                continue
            }
            return true
        }
        return false
    }

    // MARK: - Seam misspellings

    /// The joined word across the caret seam when the mid-word rule applies, or nil when any of
    /// the narrowing conditions exempt it.
    private static func misspellingCandidateSeamWord(
        precedingText: String,
        completion: String
    ) -> String? {
        guard let lastBefore = precedingText.last, lastBefore.isLetter,
              let firstAfter = completion.first, firstAfter.isLetter
        else { return nil }

        let head = trailingLetterRun(of: precedingText)
        let tail = leadingLetterRun(of: completion)
        let seamWord = head + tail

        guard seamWord.count >= minimumSeamWordLength else { return nil }
        // Capitalized joins are usually names or brands the dictionary cannot know.
        guard let firstCharacter = seamWord.first, firstCharacter.isLowercase else { return nil }
        guard !containsCJK(seamWord) else { return nil }
        return seamWord
    }

    /// A mid-word join whose head is capitalized only because it opens a sentence (or the text).
    /// Returns the joined word plus the typed head, or nil when the capital could plausibly mark a
    /// name: mid-sentence, all-caps, or camel-cased heads (`iPhone`, `McDonald`) are left alone.
    private static func sentenceInitialSeamWord(
        precedingText: String,
        completion: String
    ) -> (word: String, head: String)? {
        guard let lastBefore = precedingText.last, lastBefore.isLetter,
              let firstAfter = completion.first, firstAfter.isLetter
        else { return nil }

        let head = trailingLetterRun(of: precedingText)
        let tail = leadingLetterRun(of: completion)
        let seamWord = head + tail
        guard head.count >= 3, seamWord.count >= minimumSeamWordLength,
              let first = head.first, first.isUppercase,
              !head.dropFirst().contains(where: { $0.isUppercase }),
              !tail.contains(where: { $0.isUppercase }),
              !containsCJK(seamWord)
        else { return nil }

        // What precedes the head, ignoring spaces, must be nothing at all, a sentence end, a
        // newline (a new line usually starts a new sentence), or an opening quote or bracket
        // (quoted speech opens with its own capital). Names inside quotes stay protected by the
        // correction rule in `verdict`, not by this boundary test.
        let beforeHead = precedingText.dropLast(head.count)
        let significant = beforeHead.reversed().drop(while: { $0 == " " || $0 == "\t" })
        guard let boundary = significant.first else {
            return (seamWord, head)
        }
        let isSentenceStart = sentenceTerminators.contains(boundary)
            || boundary.isNewline
            || openingDecoration.contains(boundary)
        return isSentenceStart ? (seamWord, head) : nil
    }

    private static let sentenceTerminators: Set<Character> = [".", "!", "?", "\u{2026}"]
    private static let openingDecoration: Set<Character> = ["\"", "'", "(", "[", "\u{201C}", "\u{2018}", "\u{00AB}"]

    /// True when a checker guess is a single word that starts with exactly what the writer typed:
    /// the evidence that they were spelling that word and the model broke it.
    private static func continuesTypedHead(_ correction: String, head: String, seamWord: String) -> Bool {
        let candidate = correction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !candidate.contains(" ")
            && candidate != seamWord.lowercased()
            && candidate.hasPrefix(head.lowercased())
    }

    /// Digits that stand in for a letter they resemble, as OCR-trained and leetspeak-contaminated
    /// models produce them (`ati0ns`, `1tely`).
    private static let digitLookalikes: [Character: [Character]] = [
        "0": ["o"], "1": ["i", "l"], "3": ["e"], "4": ["a"], "5": ["s"], "7": ["t"], "8": ["b"]
    ]

    /// The joined token when the continuation carries exactly one digit wedged between letters AND
    /// replacing that digit with a lookalike letter produces a known word. The dictionary check is
    /// what keeps real alphanumerics (`covid19`, `gpt4o`, `utf8`) out of reach: they do not de-leet
    /// into words. The head must be three letters or more, which also spares `b2b`, `p2p`, `i18n`.
    private static func digitSubstitutedSeamWord(
        precedingText: String,
        completion: String,
        spellingAssessment: (String) -> SpellingAssessment
    ) -> String? {
        guard let lastBefore = precedingText.last, lastBefore.isLetter else { return nil }
        let head = trailingLetterRun(of: precedingText)
        guard head.count >= 3, !containsCJK(head) else { return nil }

        let tail = completion.prefix(while: { $0.isLetter || $0.isNumber })
        let characters = Array(head + tail)
        let digitIndices = characters.indices.filter { characters[$0].isNumber }
        guard digitIndices.count == 1, let index = digitIndices.first,
              index > 0, index < characters.count - 1,
              characters[index - 1].isLetter, characters[index + 1].isLetter,
              let replacements = digitLookalikes[characters[index]]
        else { return nil }

        for replacement in replacements {
            var repaired = characters
            repaired[index] = replacement
            if spellingAssessment(String(repaired)) == .known {
                return String(characters)
            }
        }
        return nil
    }

    private enum LeadingWordProbe {
        case notApplicable
        case incomplete
        case candidate(word: String, isComplete: Bool)
    }

    /// Finds the first lexical word after boundary whitespace or punctuation. Apostrophes and
    /// hyphens between letters remain part of the word (`doesn't`, `state-of-the-art`) so the spell
    /// checker sees the same natural-language token the user sees.
    private static func leadingWordProbe(
        precedingText: String,
        completion: String
    ) -> LeadingWordProbe {
        guard !completion.isEmpty else {
            return .incomplete
        }

        guard let wordStart = completion.firstIndex(where: { $0.isLetter }) else {
            // Whitespace and opening punctuation may arrive before the first streamed word. Digits
            // make the token code/version-like, so the conservative spelling rule does not apply.
            return completion.allSatisfy({ $0.isWhitespace || $0.isPunctuation || $0.isSymbol })
                ? .incomplete
                : .notApplicable
        }

        let boundaryPrefix = completion[..<wordStart]
        guard !boundaryPrefix.contains(where: { $0.isNumber }) else {
            return .notApplicable
        }

        // A digit anywhere in the same whitespace-delimited token makes it code/version-like. Scan
        // the whole token before extracting its leading letter run so `ecrir2` is not misread as the
        // correctable natural-language word `ecrir`.
        let tokenEnd = completion[wordStart...].firstIndex(where: { $0.isWhitespace })
            ?? completion.endIndex
        guard !completion[wordStart..<tokenEnd].contains(where: { $0.isNumber }) else {
            return .notApplicable
        }

        // A bare apostrophe or hyphen can continue the word before the caret (`don` + `'t`). Any
        // other prefix character establishes a real boundary before the generated word.
        if precedingText.last?.isLetter == true,
           boundaryPrefix.allSatisfy({ isWordConnector($0) }) {
            return .notApplicable
        }

        var wordEnd = wordStart
        var endsInDanglingConnector = false
        while wordEnd < completion.endIndex {
            let character = completion[wordEnd]
            if character.isLetter {
                wordEnd = completion.index(after: wordEnd)
                continue
            }
            let next = completion.index(after: wordEnd)
            if isWordConnector(character), next < completion.endIndex,
               completion[next].isLetter {
                wordEnd = next
                continue
            }
            endsInDanglingConnector = isWordConnector(character)
                && next == completion.endIndex
            break
        }

        let word = String(completion[wordStart..<wordEnd])
        let letters = word.filter(\.isLetter)
        let isComplete = wordEnd < completion.endIndex && !endsInDanglingConnector
        guard letters.first?.isLowercase == true,
              !letters.dropFirst().contains(where: { $0.isUppercase }),
              !containsCJK(word) else {
            return .notApplicable
        }
        guard letters.count >= minimumSeamWordLength else {
            return isComplete ? .notApplicable : .incomplete
        }
        return .candidate(word: word, isComplete: isComplete)
    }

    /// Apostrophes and hyphens bind adjacent letter runs into one natural-language token.
    private static func isWordConnector(_ character: Character) -> Bool {
        character == "'" || character == "’" || character == "-"
    }

    private static func trailingRunLength(of text: String, character: Character) -> Int {
        text.reversed().prefix(while: { $0 == character }).count
    }

    private static func trailingLetterRun(of text: String) -> String {
        String(text.reversed().prefix(while: { $0.isLetter }).reversed())
    }

    private static func leadingLetterRun(of text: String) -> String {
        String(text.prefix(while: { $0.isLetter }))
    }

    /// Han, kana, and Hangul ranges; CJK has no space-delimited words, so a "seam word" is not a
    /// meaningful unit there and the spelling dictionaries do not cover these scripts. The
    /// 0x2E80-0x9FFF block already spans the kana ranges, so they are not listed separately.
    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x2E80...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF65...0xFF9F:
                return true
            default:
                return false
            }
        }
    }
}
