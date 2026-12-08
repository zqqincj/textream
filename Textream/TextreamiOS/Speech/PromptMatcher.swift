import Foundation

struct PromptMatcher {
    // Speech recognition can omit short phrases. Keep matching evidence strict,
    // but allow the confirmed text to catch up to the next spoken phrase.
    private static let maximumSpokenSkip = 8
    private static let maximumSourceSkip = 12
    private static let maximumSubstitutionMismatches = 1

    private(set) var source: PromptScript
    private(set) var recognizedCharacterCount: Int
    private(set) var matchStartOffset: Int
    private var recentMatchPositions: [Int] = []

    init(source: PromptScript, startingAt offset: Int = 0) {
        self.source = source
        let start = SpeechTextAlignment.advancePastAnnotations(
            in: source.text,
            ranges: source.annotationRanges,
            from: offset
        )
        recognizedCharacterCount = start
        matchStartOffset = start
    }

    mutating func reset(source: PromptScript, startingAt offset: Int = 0) {
        self = PromptMatcher(source: source, startingAt: offset)
    }

    mutating func restartFromCurrentProgress() {
        matchStartOffset = recognizedCharacterCount
        recentMatchPositions.removeAll(keepingCapacity: true)
    }

    @discardableResult
    mutating func jump(to offset: Int) -> Int {
        let clamped = max(0, min(offset, source.characterCount))
        let target = SpeechTextAlignment.advancePastAnnotations(
            in: source.text,
            ranges: source.annotationRanges,
            from: clamped
        )
        recognizedCharacterCount = target
        matchStartOffset = target
        recentMatchPositions.removeAll(keepingCapacity: true)
        return target
    }

    @discardableResult
    mutating func match(transcript: String) -> Int {
        guard !transcript.isEmpty, matchStartOffset < source.characterCount else {
            return recognizedCharacterCount
        }

        let characterResult = characterLevelMatch(spoken: transcript)
        let wordResult = wordLevelMatch(spoken: transcript)
        let best = SpeechTextAlignment.bestOffset(
            characterResult: characterResult,
            wordResult: wordResult
        )
        let rawCandidate = min(matchStartOffset + best, source.characterCount)
        let candidate = SpeechTextAlignment.advancePastAnnotations(
            in: source.text,
            ranges: source.annotationRanges,
            from: rawCandidate
        )
        guard candidate > recognizedCharacterCount else { return recognizedCharacterCount }

        recentMatchPositions.append(candidate)
        if recentMatchPositions.count > 3 { recentMatchPositions.removeFirst() }
        let confirmed = recentMatchPositions.filter { abs($0 - candidate) <= 12 }.count >= 2

        if SpeechTextAlignment.shouldCommit(
            characterResult: characterResult,
            wordResult: wordResult,
            current: recognizedCharacterCount,
            rawCandidate: rawCandidate,
            candidate: candidate,
            confirmed: confirmed
        ) {
            recognizedCharacterCount = candidate
        }
        return recognizedCharacterCount
    }

    private func characterLevelMatch(spoken: String) -> Int {
        let remainingSource = String(source.text.dropFirst(matchStartOffset))
        let sourceCharacters = Array(remainingSource.lowercased())
        let spokenCharacters = Array(Self.normalize(spoken))
        var sourceIndex = 0
        var spokenIndex = 0
        var lastGoodSourceIndex = 0
        var substitutionMismatches = 0

        while sourceIndex < sourceCharacters.count && spokenIndex < spokenCharacters.count {
            let sourceCharacter = sourceCharacters[sourceIndex]
            let spokenCharacter = spokenCharacters[spokenIndex]

            if sourceCharacter == "[",
               let closingIndex = sourceCharacters[sourceIndex...].firstIndex(of: "]") {
                sourceIndex = closingIndex + 1
                lastGoodSourceIndex = sourceIndex
                continue
            }
            if !sourceCharacter.isLetter && !sourceCharacter.isNumber {
                sourceIndex += 1
                continue
            }
            if !spokenCharacter.isLetter && !spokenCharacter.isNumber {
                spokenIndex += 1
                continue
            }

            if sourceCharacter == spokenCharacter {
                sourceIndex += 1
                spokenIndex += 1
                lastGoodSourceIndex = sourceIndex
                continue
            }

            var found = false
            let maxSpokenSkip = min(
                Self.maximumSpokenSkip,
                spokenCharacters.count - spokenIndex - 1
            )
            if maxSpokenSkip >= 1 {
                for skip in 1...maxSpokenSkip where spokenCharacters[spokenIndex + skip] == sourceCharacter {
                    spokenIndex += skip
                    found = true
                    break
                }
            }
            if found { continue }

            let maxSourceSkip = min(
                Self.maximumSourceSkip,
                sourceCharacters.count - sourceIndex - 1
            )
            if maxSourceSkip >= 1 {
                for skip in 1...maxSourceSkip where sourceCharacters[sourceIndex + skip] == spokenCharacter {
                    sourceIndex += skip
                    found = true
                    break
                }
            }
            if found { continue }

            // Speech recognition occasionally substitutes a character while
            // the speaker is clearly progressing through the script. Permit
            // a small number of substitutions instead of waiting for an
            // exact character match and making the follower feel stuck.
            if substitutionMismatches < Self.maximumSubstitutionMismatches {
                sourceIndex += 1
                spokenIndex += 1
                substitutionMismatches += 1
                lastGoodSourceIndex = sourceIndex
                continue
            }
            spokenIndex += 1
            substitutionMismatches = 0
        }

        while sourceIndex < sourceCharacters.count {
            if sourceCharacters[sourceIndex] == "[",
               let closingIndex = sourceCharacters[sourceIndex...].firstIndex(of: "]") {
                sourceIndex = closingIndex + 1
                lastGoodSourceIndex = sourceIndex
            } else if !sourceCharacters[sourceIndex].isLetter && !sourceCharacters[sourceIndex].isNumber {
                sourceIndex += 1
                lastGoodSourceIndex = sourceIndex
            } else {
                break
            }
        }
        return lastGoodSourceIndex
    }

    private func wordLevelMatch(spoken: String) -> Int {
        let sourceWords = source.words.drop(while: { $0.characterRange.upperBound <= matchStartOffset })
        let spokenWords = splitPromptTextIntoWords(spoken.lowercased())
        var sourceIndex = sourceWords.startIndex
        var spokenIndex = 0

        while sourceIndex < sourceWords.endIndex && spokenIndex < spokenWords.count {
            let current = sourceWords[sourceIndex]
            if current.isAnnotation {
                sourceIndex += 1
                continue
            }

            let precedingCharacters = max(0, matchStartOffset - current.characterRange.lowerBound)
            let sourceWord = current.text.dropFirst(precedingCharacters).lowercased()
                .filter { $0.isLetter || $0.isNumber }
            let spokenWord = spokenWords[spokenIndex].filter { $0.isLetter || $0.isNumber }
            if sourceWord == spokenWord || Self.isFuzzyMatch(sourceWord, spokenWord) {
                sourceIndex += 1
                spokenIndex += 1
                continue
            }

            var foundSpoken = false
            let maximumSpokenSkip = min(
                Self.maximumSpokenSkip,
                spokenWords.count - spokenIndex - 1
            )
            if maximumSpokenSkip >= 1 {
                for skip in 1...maximumSpokenSkip {
                    let next = spokenWords[spokenIndex + skip].filter { $0.isLetter || $0.isNumber }
                    if sourceWord == next || Self.isFuzzyMatch(sourceWord, next) {
                        spokenIndex += skip
                        foundSpoken = true
                        break
                    }
                }
            }
            if foundSpoken { continue }

            var foundSource = false
            let maximumSourceSkip = min(
                Self.maximumSourceSkip,
                sourceWords.endIndex - sourceIndex - 1
            )
            if maximumSourceSkip >= 1 {
                for skip in 1...maximumSourceSkip {
                    let next = sourceWords[sourceIndex + skip]
                    guard !next.isAnnotation else { continue }
                    let readableText = next.text.lowercased().filter { $0.isLetter || $0.isNumber }
                    if readableText == spokenWord || Self.isFuzzyMatch(readableText, spokenWord) {
                        sourceIndex += skip
                        foundSource = true
                        break
                    }
                }
            }
            if foundSource { continue }

            if sourceWord.isEmpty {
                sourceIndex += 1
            } else {
                spokenIndex += 1
            }
        }

        while sourceIndex < sourceWords.endIndex, sourceWords[sourceIndex].isAnnotation {
            sourceIndex += 1
        }
        guard sourceIndex > sourceWords.startIndex else { return 0 }

        let end = sourceIndex < sourceWords.endIndex
            ? sourceWords[sourceIndex].characterRange.lowerBound : source.characterCount
        return end - matchStartOffset
    }

    static func isFuzzyMatch(_ first: String, _ second: String) -> Bool {
        guard !first.isEmpty, !second.isEmpty else { return false }
        if first == second { return true }
        let shorter = min(first.count, second.count)
        if shorter >= 3 && (first.hasPrefix(second) || second.hasPrefix(first)) { return true }
        let sharedPrefix = zip(first, second).prefix(while: { $0 == $1 }).count
        if shorter >= 3 && sharedPrefix >= max(3, shorter * 3 / 5) { return true }
        let distance = editDistance(first, second)
        if shorter <= 2 { return false }
        if shorter <= 4 { return distance <= 1 }
        if shorter <= 8 { return distance <= 2 }
        return distance <= max(first.count, second.count) / 3
    }

    static func editDistance(_ first: String, _ second: String) -> Int {
        let firstCharacters = Array(first)
        let secondCharacters = Array(second)
        guard !firstCharacters.isEmpty else { return secondCharacters.count }
        guard !secondCharacters.isEmpty else { return firstCharacters.count }
        var row = Array(0...secondCharacters.count)
        for firstIndex in 1...firstCharacters.count {
            var previous = row[0]
            row[0] = firstIndex
            for secondIndex in 1...secondCharacters.count {
                let temporary = row[secondIndex]
                row[secondIndex] = firstCharacters[firstIndex - 1] == secondCharacters[secondIndex - 1]
                    ? previous
                    : min(previous, row[secondIndex], row[secondIndex - 1]) + 1
                previous = temporary
            }
        }
        return row[secondCharacters.count]
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber || $0.isWhitespace }
    }
}
