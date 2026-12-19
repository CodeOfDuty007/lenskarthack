// swift-tools-version:5.9
// Assignment A core: platform-independent speech contract, session lifecycle,
// text reconciliation and speaker attribution. No external dependencies.
// Ownership (single writer per folder) is in OWNERSHIP.md. Only C1 edits this file.
import PackageDescription

let package = Package(
    name: "MeetingSpeechCore",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .library(name: "MeetingContract", targets: ["MeetingContract"]),
        .library(name: "MeetingSession", targets: ["MeetingSession"]),
        .library(name: "SpeechText", targets: ["SpeechText"]),
        .library(name: "SpeakerAttribution", targets: ["SpeakerAttribution"]),
    ],
    targets: [
        .target(name: "MeetingContract"),
        .target(name: "MeetingSession", dependencies: ["MeetingContract"]),
        .target(name: "SpeechText", dependencies: ["MeetingContract"]),
        .target(name: "SpeakerAttribution", dependencies: ["MeetingContract"]),
        .target(name: "MeetingTestSupport", dependencies: ["MeetingContract"],
                path: "Tests/MeetingTestSupport"),
        .testTarget(name: "MeetingContractTests", dependencies: ["MeetingContract"]),
        .testTarget(name: "MeetingSessionTests", dependencies: ["MeetingSession", "MeetingContract"]),
        .testTarget(name: "SpeechTextTests", dependencies: ["SpeechText", "MeetingContract"]),
        .testTarget(name: "SpeakerAttributionTests", dependencies: ["SpeakerAttribution", "MeetingContract"]),
        .testTarget(name: "HandoffTests", dependencies: ["MeetingContract", "MeetingSession",
                                                        "SpeechText", "SpeakerAttribution", "MeetingTestSupport"]),
    ]
)
