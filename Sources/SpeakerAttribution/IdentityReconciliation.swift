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
                activity[label, default: []].reduce(0) { total, span in
                    total + meeting.activity[id, default: []].coveredMS(in: span)
                }
            }
        }
        let matches = OverlapAssignment(weights).uniqueColumns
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
                let reference = meeting.clean[id, default: []]
                let supported = solo.contains { !reference.intersections(with: $0).isEmpty }
                result[label] = supported ? .existing(id) : .review(.noCleanSupport)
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
