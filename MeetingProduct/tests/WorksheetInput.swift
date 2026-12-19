#if WORKSHEET_TESTS
// Fictional development worksheet. Input only. Do not register in the phone target.
enum WorksheetInput {
    static let original: [(String, String)] = [
        ("A", "Main Riya hoon. Kabir, can you send the vendor quote?"),
        ("B", "Main Kabir hoon. Haan, main vendor quote Friday tak bhej dunga."),
        ("C", "Main Meera hoon. Main Thursday ko cost sheet review karungi."),
        ("A", "Jaipur pilot ka budget pachaas hazaar rupaye hai. Airport kiosk bhi try karein?"),
        ("C", "Quote Friday ko?"),
        ("B", "Friday nahi. Monday tak bhejunga."),
        ("C", "Cost sheet Thursday subah das baje review karungi. Approval abhi pending hai."),
        ("A", "Final decision. Sirf Jaipur pilot karenge, budget fifty thousand rupees. Airport kiosk drop karte hain."),
        ("B", "Signage verify karna hai. Abhi kisi ko assign nahi kiya. Date bhi open hai."),
    ]
    static func rows(_ changes: [Int: String] = [:], unresolved: Set<Int> = []) -> [LocalBrief.Turn] {
        original.enumerated().map { index, pair in
            let id = index + 1
            return LocalBrief.Turn(id: id, speaker: unresolved.contains(id) ? nil : pair.0,
                                   text: changes[id] ?? pair.1, uncertainSpeaker: unresolved.contains(id))
        }
    }
}
#endif
