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
    /// Reconcile local labels in this pass against one meeting's activity on
    /// the same capture clock. Pass all reserved IDs, even for absent voices.
    /// A window without shared speech cannot distinguish a return from a new
    /// voice. Supply independently established joiners in that case.
    enum Pass {
        case fullTimeline
        case window(confirmedNew: Set<Int>)
    }

    // Trial gates on shared solo activity, in milliseconds. A short
    // boundary shift is only tolerable if the other voice is accounted for.
    static let minimumCleanSupportMS = 20
    private static let boundaryToleranceMS = 100

    func reconcile(
        against meeting: SpeakerTimeline,
        reservedIDs: Set<Int> = [],
        pass: Pass
    ) -> [Int: IdentityMatch] {
        let local = activity.keys.sorted()
        let previous = meeting.activity.keys.sorted()
        if hasInvalidActivity || meeting.hasInvalidActivity {
            return Dictionary(uniqueKeysWithValues: local.map { ($0, .review(.invalidActivity)) })
        }
        var reserved = reservedIDs.union(previous)
        let firstPass = reserved.isEmpty
        let confirmedNew: Set<Int>
        switch pass {
        case .fullTimeline: confirmedNew = []
        case .window(let labels): confirmedNew = labels
        }
        let weights = local.map { label in
            // An independently confirmed joiner cannot compete for an old
            // identity, even when the new voice interrupts an old one.
            if confirmedNew.contains(label) { return Array(repeating: 0, count: previous.count) }
            return previous.map { id in
                clean[label, default: []].reduce(0) { total, span in
                    total + meeting.clean[id, default: []].coveredMS(in: span)
                }
            }
        }
        let matches = OverlapAssignment(weights).uniqueColumns
        // A transfer needs both an absolute floor and at least one fifth
        // of the shorter solo history. Tiny accidental intersections on
        // long recordings must not qualify as established voices.
        let supported = matches.filter { row, column in
            let support = weights[row][column]
            let localMS = clean[local[row], default: []].reduce(0) { $0 + $1.count }
            let oldMS = meeting.clean[previous[column], default: []].reduce(0) { $0 + $1.count }
            let shorter = min(localMS, oldMS)
            return support >= Self.minimumCleanSupportMS && support > (shorter - 1) / 5
        }
        let matchedColumns = Set(supported.values)
        var result: [Int: IdentityMatch] = [:]
        var nextID = 1
        for (row, label) in local.enumerated() {
            let solo = clean[label, default: []]
            guard !solo.isEmpty else {
                result[label] = .review(.noCleanSupport)
                continue
            }
            if let column = matches[row] {
                let id = previous[column]
                let support = weights[row][column]
                guard supported[row] != nil else {
                    result[label] = .review(.noCleanSupport)
                    continue
                }

                // A local cluster spanning two established voices cannot
                // safely inherit either identity across all its fragments.
                let merged = weights[row].indices.contains { other in
                    let conflict = weights[row][other]
                    return other != column && conflict >= Self.minimumCleanSupportMS
                        && (conflict > Self.boundaryToleranceMS || !matchedColumns.contains(other))
                }
                // Demand a global margin. Discount this edge by 20% and
                // require it to remain compulsory in the optimal assignment.
                var discounted = weights
                discounted[row][column] -= support / 5
                if merged || OverlapAssignment(discounted).uniqueColumns[row] != column {
                    result[label] = .review(.ambiguousOrSplit)
                } else {
                    result[label] = .existing(id)
                }
            } else if weights[row].contains(where: { $0 > 0 }) {
                // A competing split or tied optimum must never inherit edits.
                result[label] = .review(.ambiguousOrSplit)
            } else if case .window = pass, !firstPass, !confirmedNew.contains(label) {
                result[label] = .review(.noSharedEvidence)
            } else {
                while reserved.contains(nextID) { nextID += 1 }
                result[label] = .new(nextID)
                reserved.insert(nextID)
            }
        }
        return result
    }
}
