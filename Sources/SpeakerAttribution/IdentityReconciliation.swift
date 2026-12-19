enum IdentityMatch: Equatable {
    enum Issue: Hashable {
        case invalidActivity, ambiguousOrSplit, noCleanSupport, noSharedEvidence
    }

    case existing(Int)
    case new(Int)
    case review(Issue)

    var meetingLabel: Int? {
        switch self {
        case .existing(let id), .new(let id): return id
        case .review: return nil
        }
    }
}

extension AttributionFragment {
    /// Keep local evidence intact for voice checks. Publish only the meeting
    /// decision, never the raw window label, even if the integers coincide.
    func meetingDecision(using matches: [Int: IdentityMatch]) -> WordEvidence.Decision {
        guard let local = decision.label else { return decision }
        switch matches[local] ?? .review(.noSharedEvidence) {
        case .existing(let id), .new(let id): return .assigned(id)
        case .review(let issue): return .unresolved([.identityReview(issue)])
        }
    }
}

extension SpeakerTimeline {
    /// A label without an anchor may be a returning voice. Only independent
    /// evidence can confirm a new voice once the meeting has identities.
    enum Pass {
        case rerun(confirmedNew: Set<Int>)
        case window(confirmedNew: Set<Int>)

        static let fullTimeline = Pass.rerun(confirmedNew: [])
    }

    private static let boundaryToleranceMS = 100

    /// Both inputs have already unioned each label's activity and excluded
    /// simultaneous speech. Intersect before applying the continuous minimum.
    private func sharedSolo(_ label: Int, with reference: [Range<Int>]) -> [Range<Int>] {
        clean[label, default: []].flatMap { span in
            reference.intersections(with: span).map { $0.clamped(to: span) }
        }
    }

    /// A small discrepancy must border a supported run and lie in the same
    /// uninterrupted solo span on at least one pass. A short isolated turn
    /// is a conflict even if the silences on either side are very short.
    private static func isBoundary(_ conflict: Range<Int>, near anchors: [Range<Int>],
                                   in solo: [Range<Int>], minimumMS: Int) -> Bool {
        guard conflict.count <= boundaryToleranceMS,
              let run = solo.intersections(with: conflict).first else { return false }
        return anchors.intersections(with: run).contains { anchor in
            guard anchor.count >= minimumMS else { return false }
            let gap = max(anchor.lowerBound, conflict.lowerBound) - min(anchor.upperBound, conflict.upperBound)
            return gap <= boundaryToleranceMS
        }
    }

    func reconcile(
        against meeting: SpeakerTimeline,
        reservedIDs: Set<Int> = [],
        pass: Pass,
        thresholds: CoverageThresholds = .init()
    ) -> [Int: IdentityMatch] {
        let local = activity.keys.sorted()
        let previous = meeting.activity.keys.sorted()
        let minimum = thresholds.effectiveVoiceMinimumMS
        guard !hasInvalidActivity, !meeting.hasInvalidActivity, minimum > 0 else {
            return Dictionary(uniqueKeysWithValues: local.map { ($0, .review(.invalidActivity)) })
        }
        var reserved = reservedIDs.union(previous)
        // Only an initial window seeds a meeting. A rerun after a pass with
        // no activity must still protect identities from earlier revisions.
        let initialWindow: Bool
        let confirmedNew: Set<Int>
        switch pass {
        case .rerun(let labels):
            initialWindow = false
            confirmedNew = labels
        case .window(let labels):
            initialWindow = reserved.isEmpty
            confirmedNew = labels
        }
        // Short intersections can veto a conflicting transfer, but never
        // contribute weight, even when many of them add up to the minimum.
        let shared = local.map { label in
            previous.map { id in
                confirmedNew.contains(label) ? [] : sharedSolo(label, with: meeting.clean[id, default: []])
            }
        }
        let weights = shared.map { row in
            row.map { spans in
                spans.reduce(0) { $0 + ($1.count >= minimum ? $1.count : 0) }
            }
        }
        // Compare against the best alternative one-to-one assignment.
        // A transfer must still be compulsory after a 20% discount.
        let matches = OverlapAssignment(weights).uniqueColumns.filter { row, column in
            var discounted = weights
            discounted[row][column] -= weights[row][column] / 5
            return OverlapAssignment(discounted).uniqueColumns[row] == column
        }
        let owner = Dictionary(uniqueKeysWithValues: matches.map { ($1, $0) })
        var result: [Int: IdentityMatch] = [:]
        var nextID = 1
        for (row, label) in local.enumerated() {
            let solo = clean[label, default: []]
            guard !solo.isEmpty else {
                result[label] = .review(.noCleanSupport)
                continue
            }
            if let column = matches[row] {
                let merged = previous.indices.contains { other in
                    guard other != column, !shared[row][other].isEmpty else { return false }
                    guard let otherRow = owner[other] else { return true }
                    let reference = meeting.clean[previous[other], default: []]
                    return shared[row][other].contains { conflict in
                        !Self.isBoundary(conflict, near: shared[row][column], in: solo, minimumMS: minimum)
                            && !Self.isBoundary(conflict, near: shared[otherRow][other],
                                                in: reference, minimumMS: minimum)
                    }
                }
                result[label] = merged ? .review(.ambiguousOrSplit) : .existing(previous[column])
            } else if confirmedNew.contains(label) || (initialWindow && solo.contains { $0.count >= minimum }) {
                while reserved.contains(nextID) { nextID += 1 }
                result[label] = .new(nextID)
                reserved.insert(nextID)
            } else if weights[row].contains(where: { $0 > 0 }) {
                result[label] = .review(.ambiguousOrSplit)
            } else {
                result[label] = .review(.noSharedEvidence)
            }
        }
        return result
    }
}
