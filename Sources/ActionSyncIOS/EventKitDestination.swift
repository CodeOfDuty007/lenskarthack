// COMPILE-UNVERIFIED — iOS 17+. The host must provide NSRemindersFullAccessUsageDescription
// and NSCalendarsFullAccessUsageDescription before offering this destination.
#if os(iOS)
import Foundation
@preconcurrency import EventKit
import ActionSync

public actor EventKitDestination: ActionDestination {
    public nonisolated let kind = ActionDestinationKind.eventKit
    private let store = EKEventStore()
    private let listName = "Meeting actions"

    public init() {}

    /// Core provides one receipt slot. Keep the bare calendarItemIdentifier
    /// for reminder-only deliveries and an opaque pair for timed actions.
    private struct Receipt: Codable {
        let reminder: String
        let event: String?

        static func read(_ value: String) throws -> Receipt {
            if value.hasPrefix("{") {
                return try JSONDecoder().decode(Self.self, from: Data(value.utf8))
            }
            return Receipt(reminder: value, event: nil)
        }

        func encoded() throws -> String {
            guard event != nil else { return reminder }
            return String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        }
    }

    public func deliver(_ operation: OutboxOperation, item: ActionItem) async -> DeliveryResult {
        if operation == .upsert && (item.needsReview || item.superseded || item.deletedAt != nil) {
            return .failed(reason: "Review this action before syncing.")
        }
        let receipt: Receipt?
        do {
            receipt = try item.receipts[.eventKit].map(Receipt.read)
        } catch {
            return .failed(reason: "Invalid Reminders receipt.")
        }
        if operation == .delete && receipt == nil { return .delivered(receipt: nil) }
        let timed = operation == .upsert && item.dueHasTime ? item.dueDate : nil

        do {
            if EKEventStore.authorizationStatus(for: .reminder) != .fullAccess {
                guard try await store.requestFullAccessToReminders() else {
                    return .failed(reason: "Allow full Reminders access in Settings.")
                }
            }
            // A previously timed action can lose its time or be deleted.
            if timed != nil || receipt?.event != nil {
                if EKEventStore.authorizationStatus(for: .event) != .fullAccess {
                    guard try await store.requestFullAccessToEvents() else {
                        return .failed(reason: "Allow full Calendar access in Settings.")
                    }
                }
            }
        } catch {
            return .failed(reason: "Could not request calendar or reminder permissions.")
        }

        // No suspension between fetching objects and committing the pair.
        let priorReminder = receipt.flatMap { store.calendarItem(withIdentifier: $0.reminder) as? EKReminder }
        let priorEvent = receipt?.event.flatMap { store.calendarItem(withIdentifier: $0) as? EKEvent }
        do {
            if operation == .delete {
                if let priorReminder { try store.remove(priorReminder, commit: false) }
                if let priorEvent { try store.remove(priorEvent, span: .thisEvent, commit: false) }
                if priorReminder != nil || priorEvent != nil { try store.commit() }
                return .delivered(receipt: nil)
            }

            let reminder = priorReminder ?? EKReminder(eventStore: store)
            if priorReminder == nil {
                guard let list = try actionList() else {
                    return .failed(reason: "Set up a writable Reminders list.")
                }
                reminder.calendar = list
            }
            let event: EKEvent?
            if let timed {
                let entry = priorEvent ?? EKEvent(eventStore: store)
                if priorEvent == nil {
                    guard let calendar = store.defaultCalendarForNewEvents, calendar.allowsContentModifications else {
                        return .failed(reason: "Set a writable default calendar in Settings.")
                    }
                    entry.calendar = calendar
                }
                entry.title = item.text
                entry.isAllDay = false
                entry.startDate = timed
                entry.endDate = timed.addingTimeInterval(30 * 60)
                event = entry
            } else {
                event = nil
            }

            reminder.title = item.text
            reminder.notes = Self.notes(item)
            Self.schedule(reminder, item: item)
            reminder.isCompleted = item.done
            try store.save(reminder, commit: false)
            if let event { try store.save(event, span: .thisEvent, commit: false) }
            else if let priorEvent { try store.remove(priorEvent, span: .thisEvent, commit: false) }
            try store.commit()
            let saved = Receipt(reminder: reminder.calendarItemIdentifier, event: event?.calendarItemIdentifier)
            return .delivered(receipt: try saved.encoded())
        } catch {
            store.reset()
            return .retry(after: nil, reason: "Could not save the action in Reminders or Calendar.")
        }
    }

    private func actionList() throws -> EKCalendar? {
        if let list = store.calendars(for: .reminder).first(where: {
            $0.title == listName && $0.allowsContentModifications
        }) { return list }
        guard let source = store.sources.first(where: { $0.sourceType == .local }) ??
                store.defaultCalendarForNewReminders()?.source else { return nil }
        let list = EKCalendar(for: .reminder, eventStore: store)
        list.title = listName
        list.source = source
        try store.saveCalendar(list, commit: true)
        return list
    }

    private static func notes(_ item: ActionItem) -> String {
        let date = item.meetingDate.formatted(date: .abbreviated, time: .omitted)
        return [item.owner.map { "Owner: " + $0 }, item.meetingTitle + " · " + date,
                item.dueText.map { "Due: " + $0 }].compactMap { $0 }.joined(separator: "\n")
    }

    private static func schedule(_ reminder: EKReminder, item: ActionItem) {
        reminder.alarms = nil
        guard let date = item.dueDate else {
            reminder.dueDateComponents = nil
            reminder.startDateComponents = nil
            return
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        var fields: Set<Calendar.Component> = [.calendar, .year, .month, .day]
        if item.dueHasTime { fields.formUnion([.timeZone, .hour, .minute, .second]) }
        let components = calendar.dateComponents(fields, from: date)
        // iOS requires a Gregorian start whenever a due date is set.
        reminder.startDateComponents = components
        reminder.dueDateComponents = components
        let alarm = item.dueHasTime ? date :
            calendar.date(bySettingHour: 9, minute: 0, second: 0, of: date)
        if let alarm { reminder.addAlarm(EKAlarm(absoluteDate: alarm)) }
    }
}
#endif
