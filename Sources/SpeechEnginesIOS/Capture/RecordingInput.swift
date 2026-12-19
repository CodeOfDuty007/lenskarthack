import Foundation

/// Represents the active *input* after AVAudioEngine has started. Output
/// devices, pairing state and available-but-unselected ports are insufficient.
public enum RecordingInput: Sendable, Equatable {
    case inactive
    case interrupted
    case phone
    case glasses
    case accessory(String)

    public static func external(name: String, bluetooth: Bool) -> RecordingInput {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = label.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let prefix = words.prefix(3).joined(separator: " ")
        if bluetooth, prefix == "b by lenskart" || words.prefix(2) == ["lenskart", "b"] ||
            words.first == "bbylenskart" || words.first == "lenskartb" {
            return .glasses
        }
        return .accessory(label.isEmpty ? (bluetooth ? "Bluetooth microphone" : "External microphone") : label)
    }
}
