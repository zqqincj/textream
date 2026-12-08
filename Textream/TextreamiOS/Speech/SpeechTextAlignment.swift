import Foundation

enum SpeechTextAlignment {
    static func annotationRanges(in text: String) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var openingIndex: Int?
        for (index, character) in text.enumerated() {
            if character == "[", openingIndex == nil {
                openingIndex = index
            } else if character == "]", let start = openingIndex {
                // Speech ranges intentionally include `[]`, matching the
                // macOS follower. Editor visuals use their own nonempty regex.
                ranges.append(start..<(index + 1))
                openingIndex = nil
            }
        }
        return ranges
    }

    static func advancePastAnnotations(in text: String, ranges: [Range<Int>], from offset: Int) -> Int {
        let characters = Array(text)
        var current = max(0, min(offset, characters.count))
        var skippedAnnotation = false

        while current < characters.count {
            if let range = ranges.first(where: { $0.contains(current) }) {
                current = range.upperBound
                skippedAnnotation = true
                continue
            }
            var next = current
            while next < characters.count && characters[next].isWhitespace { next += 1 }
            if let range = ranges.first(where: { $0.lowerBound == next }) {
                current = range.upperBound
                skippedAnnotation = true
                continue
            }
            return skippedAnnotation ? next : current
        }
        return current
    }

    static func bestOffset(characterResult: Int, wordResult: Int, agreementTolerance: Int = 22) -> Int {
        abs(characterResult - wordResult) <= agreementTolerance
            ? (characterResult + wordResult) / 2
            : max(characterResult, wordResult)
    }

    static func shouldCommit(
        characterResult: Int,
        wordResult: Int,
        current: Int,
        rawCandidate: Int,
        candidate: Int,
        confirmed: Bool
    ) -> Bool {
        let bothProgressed = characterResult > 0 && wordResult > 0
        let skippedAnnotation = candidate > rawCandidate
        // A short candidate is not sufficient evidence on its own: ambient
        // music or unrelated speech can make one matcher appear to progress.
        // Require agreement from both matchers or the same candidate twice.
        return bothProgressed || skippedAnnotation || confirmed
    }
}
