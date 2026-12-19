import MeetingContract

/// Keep the full activity pass for a same-meeting rerun. Only turns and
/// speakerIDs belong in the shared OriginalTranscript.
public struct AttributedTranscript: Sendable {
    public let turns: [Turn]
    /// In order of first solo activity in this pass.
    public let speakerIDs: [SpeakerID]
    /// Labels with no clean evidence or an ambiguous mapping have no entry.
    public let speakerIDByLocalLabel: [String: SpeakerID]

    fileprivate let timeline: SpeakerTimeline
    fileprivate let localLabels: [String]
    fileprivate let nextOrdinal: Int
}

private extension SpeakerTimeline {
    // Solo ranges of distinct labels cannot begin at the same instant.
    var cleanOrder: [Int] {
        guard !hasInvalidActivity else { return [] }
        return clean.compactMap { label, spans in
            spans.first.map { (label: label, start: $0.lowerBound) }
        }.sorted { $0.start < $1.start }.map(\.label)
    }
}

public struct TranscriptAttributor: Sendable {
    public let thresholds: CoverageThresholds

    public init(thresholds: CoverageThresholds = .init()) {
        self.thresholds = thresholds
    }

    /// Word IDs must be unique within the meeting. Preserve each word's
    /// original bytes and supply missing separators only when rendering.
    public func attribute(
        words: [Word], segments: [DiarizationSegment], disputedWordIDs: Set<WordID> = []
    ) -> AttributedTranscript {
        let activity = words.isEmpty ? [] : segments
        let labels = Set(activity.map(\.localSpeaker)).sorted()
        let index = Dictionary(uniqueKeysWithValues: labels.enumerated().map { ($1, $0) })
        let timeline = SpeakerTimeline(activity.map {
            SpeakerInterval(index[$0.localSpeaker]!, $0.startMS, $0.endMS)
        })

        var ids: [SpeakerID] = []
        var mapping: [String: SpeakerID] = [:]
        for label in timeline.cleanOrder {
            let id = speakerID(ids.count + 1)
            ids.append(id)
            mapping[labels[label]] = id
        }

        // The internal integer is a source index, independent of sort order.
        let input = words.enumerated().map { offset, word in
            TimedWord(id: offset, text: word.text, startMS: word.startMS, endMS: word.endMS,
                      segmentOnly: word.timingQuality != .word,
                      uncertainText: disputedWordIDs.contains(word.id))
        }
        let turns = timeline.fragments(input, thresholds: thresholds).map { fragment in
            let first = words[fragment.id]
            let id = fragment.decision.label.flatMap { mapping[labels[$0]] }
            // A coarse segment may contain overlap without establishing
            // whether the particular word was spoken during it.
            let wordOverlap = fragment.overlap && first.timingQuality == .word
            var reasons = fragment.decision.reviewReasons
            if let minimum = thresholds.voiceCheckMinimumMS,
               timeline.voiceRecheck(fragment, minimumMS: minimum) == .ineligible(.tooShort) {
                reasons.append(.tooShortForVoiceCheck)
            }
            return Turn(
                id: "turn-\(first.id)",
                startMS: fragment.span?.lowerBound ?? first.startMS.flatMap { $0 >= 0 ? $0 : nil },
                endMS: fragment.span?.upperBound ?? first.endMS.flatMap { $0 >= 0 ? $0 : nil },
                wordIDs: fragment.words.map { words[$0.word.id].id },
                text: fragment.text, speakerID: id,
                status: wordOverlap ? .overlap : (id == nil ? .unresolved : .resolved),
                overlap: fragment.overlap,
                wordReviewReasons: fragment.uncertainText ? [.draftFinalDisagreement] : [],
                speakerReviewReasons: reasons
            )
        }
        return AttributedTranscript(turns: turns, speakerIDs: ids, speakerIDByLocalLabel: mapping,
                                    timeline: timeline, localLabels: labels, nextOrdinal: ids.count + 1)
    }

    private func speakerID(_ ordinal: Int) -> SpeakerID {
        SpeakerID(rawValue: "voice-\(ordinal)")
    }
}

private extension WordEvidence.Decision {
    var reviewReasons: [ReviewReason] {
        guard case .unresolved(let issues) = self else { return [] }
        let reasons = issues.map { issue -> ReviewReason in
            switch issue {
            case .missingTiming, .invalidTiming, .invalidActivity: return .invalidTiming
            case .noActivity, .segmentOnly, .invalidThresholds, .shortSpeakerSwitch: return .insufficientEvidence
            case .simultaneousSpeech: return .overlap
            case .insufficientCoverage: return .lowCoverage
            case .insufficientLead, .tie: return .narrowLead
            case .identityReview: return .ambiguousMapping
            }
        }
        return Set(reasons).sorted { $0.rawValue < $1.rawValue }
    }
}

public struct ReconciledTranscript: Sendable {
    /// Use this result as the previous pass for subsequent reruns.
    public let transcript: AttributedTranscript
    public let ambiguousLocalLabels: Set<String>
}

extension TranscriptAttributor {
    /// Compare two full passes of the same meeting on the original clock.
    /// Reconcile activity across the entire recording, including intervals
    /// without words. An ambiguous match never transfers a previous ID.
    public func reconcile(
        _ rerun: AttributedTranscript, with previous: AttributedTranscript
    ) -> ReconciledTranscript {
        reconcile(rerun, with: previous, confirmedNewLocalLabels: [])
    }

    /// Only supply independently confirmed new voices in the rerun's local
    /// label space. A gap or a label change alone cannot confirm a joiner.
    public func reconcile(
        _ rerun: AttributedTranscript, with previous: AttributedTranscript,
        confirmedNewLocalLabels: Set<String>
    ) -> ReconciledTranscript {
        let confirmed = Set(rerun.localLabels.indices.filter {
            confirmedNewLocalLabels.contains(rerun.localLabels[$0])
        })
        let matches = rerun.timeline.reconcile(against: previous.timeline,
                                               pass: .rerun(confirmedNew: confirmed),
                                               thresholds: thresholds)
        var next = previous.nextOrdinal
        var mapping: [String: SpeakerID] = [:]
        var ambiguous = Set<String>()
        var replacements: [SpeakerID: SpeakerID] = [:]

        // Allocate in first-clean order. Never recycle an absent voice's ID,
        // even after several successive reruns.
        for row in rerun.timeline.cleanOrder {
            let label = rerun.localLabels[row]
            guard let provisional = rerun.speakerIDByLocalLabel[label] else {
                ambiguous.insert(label)
                continue
            }
            let id: SpeakerID?
            switch matches[row] {
            case .existing(let column):
                id = previous.speakerIDByLocalLabel[previous.localLabels[column]]
            case .new:
                id = speakerID(next)
                next += 1
            case .review, nil:
                id = nil
            }
            if let id {
                mapping[label] = id
                replacements[provisional] = id
            } else {
                ambiguous.insert(label)
            }
        }

        let turns = rerun.turns.map { turn -> Turn in
            guard let provisional = turn.speakerID else { return turn }
            let id = replacements[provisional]
            return Turn(id: turn.id, startMS: turn.startMS, endMS: turn.endMS,
                        wordIDs: turn.wordIDs, text: turn.text, speakerID: id,
                        status: id == nil ? .unresolved : .resolved, overlap: turn.overlap,
                        wordReviewReasons: turn.wordReviewReasons,
                        speakerReviewReasons: turn.speakerReviewReasons + (id == nil ? [.ambiguousMapping] : []))
        }
        let result = AttributedTranscript(
            turns: turns, speakerIDs: rerun.speakerIDs.compactMap { replacements[$0] },
            speakerIDByLocalLabel: mapping, timeline: rerun.timeline,
            localLabels: rerun.localLabels, nextOrdinal: next
        )
        return ReconciledTranscript(transcript: result, ambiguousLocalLabels: ambiguous)
    }
}
