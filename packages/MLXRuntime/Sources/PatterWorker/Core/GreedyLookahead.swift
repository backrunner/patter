/// A punctuation token is a hint to check for EOS before queuing another GPU step.
/// Only the model's actual EOS token can stop decoding.
struct GreedyLookahead: Sendable {
    private let boundaries: Set<Int>

    init(unknownTokenID: Int?, encode: (String) -> [Int]) {
        let punctuation = [".", "?", "!", "。", "？", "！", "…", "．", "؟", "।"]
        boundaries = Set(punctuation.compactMap { mark in
            let ids = encode(mark)
            guard ids.count == 1, ids[0] != unknownTokenID else { return nil }
            return ids[0]
        })
    }

    /// Reuse the read even if another word follows, as in abbreviations or multi-sentence input.
    func readAfterBoundary(_ previous: Int?, read: () -> Int) -> Int? {
        guard let previous, boundaries.contains(previous) else { return nil }
        return read()
    }
}
