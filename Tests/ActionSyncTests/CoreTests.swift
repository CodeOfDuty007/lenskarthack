import Foundation
import Testing
@testable import ActionSync

@Test func coreTypesRoundTrip() throws {
    let item = ActionItem(id: "m#1#0#x", meetingID: "m", meetingTitle: "t", meetingDate: Date(timeIntervalSince1970: 0), summaryRevision: 1, kind: .task, text: "Send quote", updatedAt: Date(timeIntervalSince1970: 1), receipts: [.notion: "p1"])
    let back = try JSONDecoder().decode(ActionItem.self, from: JSONEncoder().encode(item))
    #expect(back == item)
}
