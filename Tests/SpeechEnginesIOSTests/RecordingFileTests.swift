#if os(macOS) || os(iOS)
@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import SpeechEnginesIOS

@available(macOS 26.0, iOS 26.0, *)
private func stereoRecording(_ url: URL, compressed: Bool) throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    var settings: [String: Any] = compressed
        ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2]
        : format.settings
    if !compressed { settings[AVLinearPCMIsNonInterleaved] = false }
    let file = try AVAudioFile(forWriting: url, settings: settings)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
    let channels = try #require(buffer.floatChannelData)
    buffer.frameLength = 48_000
    for n in 0..<48_000 {
        let signal = Float(sin(Double(n) * 2 * .pi * 440 / 48_000) * 0.4)
        channels[0][n] = n >= 12_000 && n < 24_000 ? signal : 0
        channels[1][n] = n >= 36_000 ? signal : 0
    }
    try file.write(from: buffer)
}

@Test(arguments: [false, true])
func fileReaderConvertsStereoAndKeepsSilence(compressed: Bool) async throws {
    guard #available(macOS 26.0, iOS 26.0, *) else { return }
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .appendingPathExtension(compressed ? "m4a" : "wav")
    defer { try? FileManager.default.removeItem(at: path) }
    try stereoRecording(path, compressed: compressed)
    let clip = try await RecordingFile.read(path)
    try #require(abs(clip.samples.count - 16_000) < 128)
    #expect(clip.recordedAt != nil)
    #expect(clip.samples.prefix(3_500).allSatisfy { abs($0) < 0.001 })
    #expect(clip.samples[4_300..<7_600].contains { abs($0) > 0.1 })
    #expect(clip.samples[8_400..<11_600].allSatisfy { abs($0) < 0.001 })
    #expect(clip.samples[12_500..<15_600].contains { abs($0) > 0.1 })
    #expect(FileManager.default.fileExists(atPath: path.path))
}

@Test func fileReaderRejectsRemoteURLsBeforeOpeningThem() async {
    guard #available(macOS 26.0, iOS 26.0, *) else { return }
    do {
        _ = try await RecordingFile.read(URL(string: "https://example.invalid/recording.mp3")!)
        Issue.record("Expected a local file URL requirement")
    } catch RecordingFileError.unreadable {} catch { Issue.record("Unexpected error \(error)") }
}

@Test func openInAcceptsOnlyLocalAudioAndMovieDocuments() {
    guard #available(macOS 26.0, iOS 26.0, *) else { return }
    for ext in ["m4a", "MP3", "wav", "aiff", "mov", "mp4"] {
        #expect(RecordingFile.acceptsOpenURL(URL(fileURLWithPath: "/clip.\(ext)")))
    }
    #expect(!RecordingFile.acceptsOpenURL(URL(fileURLWithPath: "/clip.txt")))
    #expect(!RecordingFile.acceptsOpenURL(URL(string: "https://example.invalid/clip.wav")!))
    #expect(!RecordingFile.acceptsOpenURL(URL(string: "buddy-notes://auth-return")!))
}
@Test func clipOnlyCodecOvershootAndRejectNonFiniteFrames() {
    var good: [Float] = [-1.2, -1, -0.2, -0.0001, 0, 0.7, 1, 1.1896]
    let accepted = good.withUnsafeMutableBufferPointer { SpeechPCM.prepare($0) }
    #expect(accepted)
    #expect(good == [-1, -1, -0.2, -0.0001, 0, 0.7, 1, 1])
    for bad in [Float.nan, .infinity, -.infinity] {
        var broken: [Float] = [0.5, bad, 0.2]
        let usable = broken.withUnsafeMutableBufferPointer { SpeechPCM.prepare($0) }
        #expect(!usable)
    }
}

@Test func fileReaderKeepsQuietSpeechAlongsideAnOvershootingPeak() async throws {
    guard #available(macOS 26.0, iOS 26.0, *) else { return }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
    let pcm = try #require(buffer.floatChannelData?[0])
    buffer.frameLength = 16_000
    for i in 0..<16_000 { pcm[i] = (i == 800 ? 1.1896 : i == 1200 ? -1.1 : 0.007) }
    do {
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
    let clip = try await RecordingFile.read(url)
    try #require(clip.samples.count == 16_000)
    #expect(clip.samples[800] == 1)
    #expect(clip.samples[1200] == -1)
    #expect(abs(clip.samples[5000] - 0.007) < 0.00001)
}
#endif
