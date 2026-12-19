import Foundation
#if os(iOS)
import SwiftUI
#endif

enum BetaHighlights {
    typealias Passage = LocalBrief.DigestPassage

    static func select(lines: [ReviewLine], original: [ReviewLine], items: [SummaryEntry]) -> [Passage] {
        let turns = ReviewLine.turns(lines).filter { turn in
            let index = turn.id - 1
            return original.indices.contains(index) && lines[index].id == original[index].id
        }
        return LocalBrief.sourceDigest(turns, items: items)
    }
}

#if os(iOS)
@MainActor
struct BetaReviewDigest: View {
    @ObservedObject var model: MeetingProduct
    let open: ([Int]) -> Void

    private var passages: [BetaHighlights.Passage] {
        guard model.phase == .done, !model.isPartial,
              model.notesPanel?.citedRows?.isEmpty != false || model.notesPanel?.isTopicLead == true,
              let record = model.record, record.id == model.meetingID else { return [] }
        let notes = model.notesPanel?.items ?? []
        let selected = model.overviewPassages
        // Keep any open question in its actionable row, with its full source.
        let filtered = selected.filter { passage in
            !notes.contains { row in
                row.category == "open" && row.text.caseInsensitiveCompare(passage.text) == .orderedSame &&
                    Set(passage.ids).isSubset(of:row.evidence)
            }
        }
        return filtered
    }

    private func needsReview(_ passage: BetaHighlights.Passage) -> Bool {
        passage.ids.contains { id in
            guard model.lines.indices.contains(id - 1) else { return true }
            let line = model.lines[id - 1]
            return line.uncertainWords || line.voiceUnclear || line.overlap
        }
    }

    private func sourceTime(_ passage: BetaHighlights.Passage) -> String {
        guard let id = passage.ids.first, model.lines.indices.contains(id - 1),
              model.lines[id - 1].timingKnown else { return "Source" }
        return MeetingPresentation.clock(model.lines[id - 1].start)
    }

    var body: some View {
        let excerpts = passages
        if !excerpts.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text(model.notesPanel?.isTopicLead == true ? "Key points" :
                    (excerpts.allSatisfy(needsReview) ? "From the transcript" : "Overview"))
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                ForEach(excerpts) { passage in
                    Button { open(passage.ids) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(verbatim: passage.text).font(.body).lineSpacing(3)
                                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            HStack(spacing: 3) {
                                Text(sourceTime(passage)).monospacedDigit()
                                Image(systemName: needsReview(passage) ? "questionmark.circle" : "arrow.up.right")
                                    .imageScale(.small).accessibilityHidden(true)
                            }
                            .font(.caption.weight(.medium))
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(needsReview(passage) ? "Check the wording or speaker in the transcript." : "Open the cited transcript turns.")
                }
            }
        }
    }
}
#endif
