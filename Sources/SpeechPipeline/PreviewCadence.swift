import MeetingContract

/// A live-only decision. The recorder and final decoder receive every sample.
struct PreviewCadence {
    private enum Activity { case muted, background, other }
    private var previousEnd: Int?
    private var decodedEnd = 0
    private var previous = Activity.other
    private var lastSignalWasStrong = false
    private var consecutiveEmpty = 0
    private var settled = false

    /// Never slow down a pending draft, failed decoder or rejected snapshot.
    mutating func observed(_ snapshot: LiveSnapshot?, empty: Bool) {
        if previousEnd != nil, let snapshot, snapshot.draftText.isEmpty {
            settled = empty || !snapshot.stableText.isEmpty
        } else {
            settled = false
        }
        consecutiveEmpty = settled && empty ? min(2, consecutiveEmpty + 1) : 0
    }

    mutating func needsRecognition(_ samples: [Float], endSample: Int) -> Bool {
        // Coalesced steps can contain a quiet tail after new speech. Check all
        // new samples, and always decode after losing any of that history.
        let added = previousEnd.map { endSample - $0 } ?? samples.count
        previousEnd = endSample
        let activity: Activity
        if added < 8_000 || added > samples.count {
            activity = .other
            lastSignalWasStrong = false
        } else {
            let tail = samples.suffix(added)
            if !tail.contains(where: { $0 != 0 }) {
                activity = .muted
            } else {
                // A soft voice keeps normal follow-ups while it still has words.
                lastSignalWasStrong = tail.contains { abs($0) >= 0.05 }
                activity = consecutiveEmpty > 0 && !lastSignalWasStrong && stationary(tail) ? .background : .other
            }
        }
        // Require a real follow-up after a pause starts. Even on uninterrupted
        // quiet input, probe again at the first step reaching four seconds or
        // half a window. No old hypothesis is counted as a fresh confirmation.
        let muted = activity == .muted && (consecutiveEmpty >= 2 || (lastSignalWasStrong && consecutiveEmpty == 0))
        let quiet = muted || (activity == .background && consecutiveEmpty >= 2)
        let canWait = settled && quiet && activity == previous && samples.count >= 48_000 &&
            endSample - decodedEnd < min(64_000, samples.count / 2)
        previous = activity
        if !canWait { decodedEnd = endSample }
        return !canWait
    }

    /// Low volume alone says little about speech. Require a narrow energy
    /// range across 20 ms frames and weak correlation between neighboring
    /// samples in every 100 ms block and over the entire new interval.
    private func stationary(_ samples: ArraySlice<Float>) -> Bool {
        var minimum = Float.greatestFiniteMagnitude, maximum: Float = 0
        var total: Float = 0, lag: Float = 0, prior: Float = 0
        var block: Float = 0, correlation: Float = 0
        var frames = 0
        for offset in stride(from: samples.startIndex, to: samples.endIndex, by: 320) {
            let end = min(samples.endIndex, offset + 320)
            var energy: Float = 0, dot: Float = 0
            for i in offset..<end {
                let value = samples[i]
                energy += value * value
                dot += value * prior
                prior = value
            }
            if end - offset >= 160 {
                let mean = energy / Float(end - offset)
                minimum = min(minimum, mean)
                maximum = max(maximum, mean)
                guard maximum < 0.0002, maximum <= 1.85 * minimum else { return false }
            }
            total += energy
            lag += dot
            block += energy
            correlation += dot
            frames += 1
            if frames == 5 {
                guard abs(correlation) < block * 0.09 else { return false }
                frames = 0
                block = 0
                correlation = 0
            }
        }
        return abs(lag) < total * 0.025
    }
}
