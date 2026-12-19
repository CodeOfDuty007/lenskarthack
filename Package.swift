// swift-tools-version:5.9
// Assignment A core: platform-independent speech contract, session lifecycle,
// text reconciliation and speaker attribution. No external dependencies.
// Ownership (single writer per folder) is in OWNERSHIP.md. Only C1 edits this file.
import PackageDescription

let package = Package(
    name: "MeetingSpeechCore",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .executable(name: "meeting-score", targets: ["meeting-score"]),
        .library(name: "MeetingContract", targets: ["MeetingContract"]),
        // Link only from test targets, never from the shipping app.
        .library(name: "MeetingTestSupport", targets: ["MeetingTestSupport"]),
        .library(name: "MeetingSession", targets: ["MeetingSession"]),
        .library(name: "SpeechText", targets: ["SpeechText"]),
        .library(name: "SpeakerAttribution", targets: ["SpeakerAttribution"]),
        .library(name: "SpeechPipeline", targets: ["SpeechPipeline"]),
        .library(name: "SpeechEnginesIOS", targets: ["SpeechEnginesIOS"]),
        .library(name: "ActionSync", targets: ["ActionSync"]),
        .library(name: "ActionSyncIOS", targets: ["ActionSyncIOS"]),
    ],
    targets: [
        .executableTarget(name: "meeting-score", dependencies: ["MeetingContract", "SpeechPipeline",
                                                               "SpeechText", "SpeakerAttribution"]),
        .testTarget(name: "MeetingScoreTests", dependencies: ["meeting-score"]),
        .target(name: "MeetingContract"),
        .target(name: "MeetingSession", dependencies: ["MeetingContract"]),
        .target(name: "SpeechText", dependencies: ["MeetingContract"]),
        .target(name: "SpeakerAttribution", dependencies: ["MeetingContract"]),
        .target(name: "SpeechPipeline", dependencies: ["MeetingContract", "MeetingSession",
                                                      "SpeechText", "SpeakerAttribution"]),
        .target(name: "SpeechEnginesIOS", dependencies: ["MeetingContract", "SpeechPipeline",
                                                        "SpeechText", "SpeakerAttribution"]),
        .testTarget(name: "SpeechPipelineTests", dependencies: ["MeetingContract", "SpeechPipeline"]),
        .testTarget(name: "SpeechEnginesIOSTests", dependencies: ["SpeechEnginesIOS"]),
        .target(name: "MeetingTestSupport", dependencies: ["MeetingContract"],
                path: "Tests/MeetingTestSupport"),
        .testTarget(name: "MeetingContractTests", dependencies: ["MeetingContract"]),
        .testTarget(name: "MeetingSessionTests", dependencies: ["MeetingSession", "MeetingContract"]),
        .testTarget(name: "SpeechTextTests", dependencies: ["SpeechText", "MeetingContract"]),
        .testTarget(name: "SpeakerAttributionTests", dependencies: ["SpeakerAttribution", "MeetingContract"]),
        .testTarget(name: "HandoffTests", dependencies: ["MeetingContract", "MeetingSession",
                                                        "SpeechText", "SpeakerAttribution", "MeetingTestSupport"]),
        // Offline action checklist + outbox (core is Foundation-only; iOS connectors guarded).
        .target(name: "ActionSync"),
        .target(name: "ActionSyncIOS", dependencies: ["ActionSync"]),
        .testTarget(name: "ActionSyncTests", dependencies: ["ActionSync"]),
    ]
)
