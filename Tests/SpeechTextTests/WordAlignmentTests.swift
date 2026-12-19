import MeetingContract
import Testing
@testable import SpeechText

struct WordAlignmentTests {
    // Frozen one-cell-per-pair recurrence from before the live alignment
    // change. Compare exact source and target positions, including empty
    // ranges. A correct edit distance alone does not establish ownership.
    private func reference(_ a: [String], _ b: [String],
                           _ timed: ((Int, Int) -> Bool)?) -> [WordEdit] {
        enum Step: UInt8 { case same, replace, remove, insert }
        let width = b.count + 1
        let unit = timed == nil ? 1 : min(a.count, b.count) + 1
        var path = Array(repeating: Step.same, count: (a.count + 1) * width)
        var previous = (0...b.count).map { $0 * unit }
        var row = previous
        for j in b.indices { path[j + 1] = .insert }
        for i in 1..<(a.count + 1) {
            row[0] = i * unit
            path[i * width] = .remove
            for j in 1..<width {
                let same = a[i - 1] == b[j - 1]
                var cost = previous[j - 1] + (same ? 0 : unit)
                if same, timed?(i - 1, j - 1) == true { cost -= 1 }
                var step: Step = same ? .same : .replace
                if previous[j] + unit < cost {
                    cost = previous[j] + unit
                    step = .remove
                }
                if row[j - 1] + unit < cost {
                    cost = row[j - 1] + unit
                    step = .insert
                }
                row[j] = cost
                path[i * width + j] = step
            }
            swap(&row, &previous)
        }
        var i = a.count, j = b.count
        var result = [WordEdit]()
        while i > 0 || j > 0 {
            let step = path[i * width + j]
            let endI = i, endJ = j
            switch step {
            case .same, .replace: i -= 1; j -= 1
            case .remove: i -= 1
            case .insert: j -= 1
            }
            if step != .same { result.append(WordEdit(source: i..<endI, target: j..<endJ)) }
        }
        return result.reversed()
    }

    private func compare(_ a: [String], _ b: [String], timed: ((Int, Int) -> Bool)? = nil) {
        let expected = reference(a, b, timed)
        let actual = wordEdits(a, b, checkCancellation: {}, sameInterval: timed)
        let identical = expected.elementsEqual(actual) {
            $0.source == $1.source && $0.target == $1.target
        }
        #expect(identical, "Source \(a.count), target \(b.count), timed \(timed != nil)")
    }

    @Test func exhaustiveShortRepetitionsKeepTimingTies() {
        // Every sequence of up to four words from two possible keys.
        let sequences = (1..<32).map { value in
            String(value, radix: 2).dropFirst().map { $0 == "1" ? "no" : "नहीं" }
        }
        for a in sequences {
            for b in sequences {
                compare(a, b)
                compare(a, b) { i, j in i / 2 == j / 2 }
                compare(a, b) { i, j in i == j + 1 }
            }
        }
    }

    @Test func unequalLengthsAndWideningBandsKeepTheSameRanges() {
        let keys = ["a", "a", "yes", "नहीं", "é", "e\u{301}", "₹500", "Friday"]
        var seed: UInt64 = 29
        func next(_ count: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return Int((seed >> 32) % UInt64(count))
        }
        for _ in 0..<80 {
            let a = (0..<next(173)).map { _ in keys[next(keys.count)] }
            let b = (0..<next(133)).map { _ in keys[next(keys.count)] }
            compare(a, b) { i, j in (i * 7 + j * 5) % 11 < 4 }
        }
    }

    @Test func midpointFallbackPreservesTiesAndAbsoluteIndices() {
        let a = (0..<1_050).map { $0.isMultiple(of: 3) ? "नहीं" : "no" }
        let b = (0..<1_210).map { $0.isMultiple(of: 4) ? "no" : "yes" }
        compare(a, b) { i, j in abs(i - j) < 2 }
        compare(b, a) { i, j in i / 3 == j / 3 }
        compare(a, b)
    }

    @Test func longNarrowBandKeepsOriginalWordPositions() throws {
        let draft = (0..<18_000).map { "w" + String($0) }
        var final = draft
        final.remove(at: 16_777)
        final.insert("कल", at: 901)
        let changes = wordEdits(draft, final) { i, j in abs(i - j) <= 1 }
        try #require(changes.count == 2)
        #expect(changes[0].source == 901..<901)
        #expect(changes[0].target == 901..<902)
        #expect(changes[1].source == 16_777..<16_778)
        #expect(changes[1].target == 16_778..<16_778)
    }

    @Test func cancellationInterruptsAlignmentWithoutReturningCleanText() {
        let draft = (0..<2_500).map { _ in RecognizedToken(text: "no", timing: .unknown) }
        let final = (0..<2_500).map { _ in RecognizedToken(text: "yes", timing: .unknown) }
        var checks = 0
        #expect(throws: CancellationError.self) {
            _ = try FinalTextBuilder.build(final: final, drafts: draft, captureDurationMS: 900_000) {
                checks += 1
                if checks == 12 { throw CancellationError() }
            }
        }
        #expect(checks == 12)
    }
}
