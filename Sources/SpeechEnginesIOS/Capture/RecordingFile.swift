#if os(iOS) || os(macOS)
@preconcurrency import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// AAC decoding, resampling and mixing can overshoot full scale, even for an
/// otherwise valid recording. The speaker engine requires normalized PCM.
/// Keep all in-range samples identical, including silence and quiet speakers.
enum SpeechPCM {
    static func prepare(_ samples: UnsafeMutableBufferPointer<Float>) -> Bool {
        for i in samples.indices {
            let value = samples[i]
            guard value.isFinite else { return false }
            if value > 1 { samples[i] = 1 }
            else if value < -1 { samples[i] = -1 }
        }
        return true
    }
}

public enum RecordingFileError: LocalizedError {
    case unreadable, missingAudio, invalidAudio, tooLong, protectedContent

    public var errorDescription: String? {
        switch self {
        case .unreadable: return "Couldn’t read this file. Download it in Files first, then try again."
        case .missingAudio: return "This file has no audio track. Choose a recording or a video with sound."
        case .invalidAudio: return "Couldn’t decode the audio. Try an M4A, MP3, WAV or a video with sound."
        case .tooLong: return "Choose a recording up to two hours long, or split it before importing."
        case .protectedContent: return "This file is protected. Choose a recording you can play and export."
        }
    }
}

/// Files supplies a scoped local URL. Keep the grant only during the read.
/// No microphone, audio session, app-owned copy or network service is involved.
@available(iOS 26.0, macOS 26.0, *)
public struct RecordingFile: Sendable {
    public let samples: [Float]
    public let recordedAt: Date?
    private static let sampleRate = 16_000
    // Bound the contiguous PCM allocation before asking AVFoundation for data.
    // At two hours the final recognizer receives 460.8 MB of mono Float32.
    private static let maxFrames = sampleRate * 60 * 120

    /// Document handoffs may also deliver app links or authentication
    /// callbacks. Match only local media, before obtaining a security scope.
    public static func acceptsOpenURL(_ url: URL) -> Bool {
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .audio) || type.conforms(to: .movie)
    }

    public static func read(_ url: URL) async throws -> RecordingFile {
        try Task.checkCancellation()
        guard url.isFileURL else { throw RecordingFileError.unreadable }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            try Task.checkCancellation()
            guard !tracks.isEmpty else { throw RecordingFileError.missingAudio }
            if try await asset.load(.hasProtectedContent) { throw RecordingFileError.protectedContent }
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0 else { throw RecordingFileError.invalidAudio }
            guard duration <= Double(maxFrames / sampleRate) else { throw RecordingFileError.tooLong }
            let dateItem = try? await asset.load(.creationDate)
            let metadataDate = try? await dateItem?.load(.dateValue)
            let fallback = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
            try Task.checkCancellation()
            let reader = try AVAssetReader(asset: asset)
            // A screen recording can carry separate microphone and app tracks.
            // Mix the audio tracks on their original time axis and skip video.
            let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            guard reader.canAdd(output) else { throw RecordingFileError.invalidAudio }
            let provider = reader.outputProvider(for: output)
            try reader.start()
            defer { if reader.status == .reading { reader.cancelReading() } }
            var samples: [Float] = []
            let frames = Int(ceil(duration * Double(sampleRate)))
            samples.reserveCapacity(min(maxFrames, frames + sampleRate))
            while let next = try await provider.next() {
                try Task.checkCancellation()
                try next.withUnsafeSampleBuffer { try append($0, to: &samples) }
            }
            try Task.checkCancellation()
            guard reader.status == .completed, !samples.isEmpty else { throw RecordingFileError.invalidAudio }
            return RecordingFile(samples: samples, recordedAt: metadataDate ?? fallback)
        } catch let problem as RecordingFileError {
            throw problem
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw CancellationError() }
            if (error as NSError).domain == NSCocoaErrorDomain { throw RecordingFileError.unreadable }
            throw RecordingFileError.invalidAudio
        }
    }

    private static func append(_ buffer: CMSampleBuffer, to samples: inout [Float]) throws {
        let count = CMSampleBufferGetNumSamples(buffer)
        if count == 0 { return } // Metadata-only marker
        guard count > 0, count <= maxFrames,
              let format = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate == Double(sampleRate),
              asbd.mChannelsPerFrame == 1, asbd.mBytesPerFrame == MemoryLayout<Float>.stride,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              let block = CMSampleBufferGetDataBuffer(buffer),
              CMBlockBufferGetDataLength(block) == count * MemoryLayout<Float>.stride
        else { throw RecordingFileError.invalidAudio }
        let time = CMSampleBufferGetPresentationTimeStamp(buffer)
        let start = time.isNumeric
            ? Int(CMTimeConvertScale(time, timescale: Int32(sampleRate), method: .default).value)
            : samples.count
        // Preserve silence before or between tracks. Remove codec priming and
        // overlapping leading frames without shifting any later utterance.
        guard start >= -maxFrames, start <= maxFrames - count else { throw RecordingFileError.tooLong }
        let skip = max(0, samples.count - start)
        guard skip < count else { return }
        if start > samples.count {
            samples.append(contentsOf: repeatElement(0, count: start - samples.count))
        }
        let valid = count - skip
        // Fill the reserved tail in place. CMBlockBuffer may be fragmented,
        // so never assume a contiguous backing pointer or Float alignment.
        let offset = samples.count
        samples.append(contentsOf: repeatElement(0, count: valid))
        try samples.withUnsafeMutableBufferPointer { storage in
            let tail = UnsafeMutableBufferPointer(rebasing: storage[offset...])
            guard let pointer = tail.baseAddress,
                  CMBlockBufferCopyDataBytes(block, atOffset: skip * MemoryLayout<Float>.stride,
                                             dataLength: valid * MemoryLayout<Float>.stride,
                                             destination: pointer) == kCMBlockBufferNoErr,
                  SpeechPCM.prepare(tail)
            else { throw RecordingFileError.invalidAudio }
        }
    }
}
#endif
