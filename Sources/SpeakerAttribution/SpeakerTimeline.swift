// All ranges are half-open milliseconds from capture start. Labels are opaque
// within a single diarization pass or a single meeting.
struct SpeakerInterval: Equatable {
    let label: Int
    let startMS: Int
    let endMS: Int

    init(_ label: Int, _ startMS: Int, _ endMS: Int) {
        self.label = label
        self.startMS = startMS
        self.endMS = endMS
    }

    var span: Range<Int>? {
        guard startMS >= 0, endMS > startMS else { return nil }
        return startMS..<endMS
    }
}

struct SpeakerTimeline {
    let original: [SpeakerInterval]
    let activity: [Int: [Range<Int>]]
    let clean: [Int: [Range<Int>]]
    let simultaneous: [Range<Int>]
    let hasInvalidActivity: Bool

    init(_ intervals: [SpeakerInterval]) {
        original = intervals
        hasInvalidActivity = intervals.contains { $0.span == nil }
        let grouped = Dictionary(grouping: intervals, by: \.label)
        activity = grouped.mapValues { group in
            var merged: [Range<Int>] = []
            for span in group.compactMap(\.span).sorted(by: { $0.lowerBound < $1.lowerBound }) {
                merged.appendUnion(span)
            }
            return merged
        }

        // Apply all events at a boundary before classifying the next slice.
        // After union each event toggles one label, even at a speaker switch.
        var events: [Int: [Int]] = [:]
        for (label, spans) in activity {
            for span in spans {
                events[span.lowerBound, default: []].append(label)
                events[span.upperBound, default: []].append(label)
            }
        }
        var solo: [Int: [Range<Int>]] = [:]
        var mixed: [Range<Int>] = []
        var active = Set<Int>()
        var previous = 0
        for time in events.keys.sorted() {
            if active.count == 1, let label = active.first {
                solo[label, default: []].appendUnion(previous..<time)
            } else if active.count > 1 {
                mixed.appendUnion(previous..<time)
            }
            active.formSymmetricDifference(events[time, default: []])
            previous = time
        }
        clean = solo
        simultaneous = mixed
    }
}

extension Array where Element == Range<Int> {
    fileprivate mutating func appendUnion(_ next: Range<Int>) {
        if let last, last.upperBound >= next.lowerBound {
            self[count - 1] = last.lowerBound..<Swift.max(last.upperBound, next.upperBound)
        } else {
            append(next)
        }
    }

    // Sorted disjoint ranges. Skip everything ending before the query.
    func intersections(with span: Range<Int>) -> ArraySlice<Element> {
        var low = 0
        var high = count
        while low < high {
            let mid = low + (high - low) / 2
            if self[mid].upperBound <= span.lowerBound {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return self[low...].prefix { $0.lowerBound < span.upperBound }
    }

    func coveredMS(in span: Range<Int>) -> Int {
        intersections(with: span).reduce(0) { $0 + $1.clamped(to: span).count }
    }
}
