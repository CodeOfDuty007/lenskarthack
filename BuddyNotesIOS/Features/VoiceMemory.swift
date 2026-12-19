import Foundation
import Combine
#if os(iOS)
import UIKit
#endif

/// Only the normalized centroid of an explicitly enrolled voice can be
/// persisted. Individual examples and their source links never leave memory.
struct VoiceSample: Sendable {
    fileprivate let examples: [[Float]]
    fileprivate let centroid: [Float]
    let turnIDs: Set<String>

    init?(vectors: [[Float]], turnIDs: Set<String>) {
        guard !turnIDs.isEmpty, (2...3).contains(vectors.count) else { return nil }
        let examples = vectors.compactMap(Self.unit)
        guard examples.count == vectors.count else { return nil }
        for i in examples.indices {
            guard examples.prefix(i).allSatisfy({ Self.cosine($0, examples[i]) >= 0.60 }) else { return nil }
        }
        var sum = examples[0]
        for vector in examples.dropFirst() {
            for i in sum.indices { sum[i] += vector[i] }
        }
        guard let centroid = Self.unit(sum) else { return nil }
        self.examples = examples
        self.centroid = centroid
        self.turnIDs = turnIDs
    }

    fileprivate static func unit(_ vector: [Float]) -> [Float]? {
        guard vector.count == 512 else { return nil } // pinned 3D-Speaker ERes2Net
        let length = vector.reduce(Float.zero) { $0 + $1 * $1 }.squareRoot()
        guard length.isFinite, length > 1e-6 else { return nil }
        return vector.map { $0 / length }
    }

    fileprivate static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(Float.zero) { $0 + $1.0 * $1.1 }
    }
}

struct RememberedVoice: Identifiable, Codable, Sendable {
    let id: UUID
    var name: String
    fileprivate let vector: [Float]
    init(name: String, sample: VoiceSample) {
        id = UUID()
        self.name = name
        vector = sample.centroid
    }
}

enum VoiceMatching {
    /// No tie breaking by rank or meeting order. These are conservative
    /// similarity gates for this extractor, not probability estimates.
    static let matchThreshold: Float = 0.74

    static func unambiguous(_ samples: [String:VoiceSample]) -> [String:VoiceSample] {
        samples.filter { key, value in
            !samples.contains { other, sample in
                other != key && VoiceSample.cosine(value.centroid, sample.centroid) >= matchThreshold
            }
        }
    }

    static func matches(_ samples: [String:VoiceSample], profiles: [RememberedVoice]) -> [String:String] {
        var byID: [String:RememberedVoice] = [:]
        for (speaker, sample) in unambiguous(samples) {
            let ranked = profiles.map { ($0, VoiceSample.cosine(sample.centroid, $0.vector)) }
                .sorted { $0.1 > $1.1 }
            guard let (best, score) = ranked.first, score >= matchThreshold,
                  score - (ranked.dropFirst().first?.1 ?? -1) >= 0.10
            else { continue }

            // A single label can contain two people. A strong average must
            // not hide a passage that matches a different saved person.
            let consistent = sample.examples.allSatisfy { example in
                let similarity = VoiceSample.cosine(example, best.vector)
                guard similarity >= 0.62 else { return false }
                return !ranked.dropFirst().contains { other, _ in
                    VoiceSample.cosine(example, other.vector) >= max(matchThreshold, similarity)
                }
            }
            guard consistent else { continue }
            byID[speaker] = best
        }
        let claims = Dictionary(grouping: byID.values, by: \.id)
        return byID.filter { claims[$0.value.id]?.count == 1 }.mapValues(\.name)
    }
}

@MainActor
final class VoiceMemory: ObservableObject {
    static let shared = VoiceMemory(directory:
        URL.applicationSupportDirectory.appendingPathComponent("BuddyVoiceProfiles", isDirectory: true))

    enum Problem: LocalizedError {
        case storage, duplicateName, duplicateVoice, expired, invalidName
        var errorDescription: String? {
            switch self {
            case .storage: "Couldn’t open remembered voices. Unlock your iPhone and try again."
            case .duplicateName: "That name already has a saved voice. Use another name or forget the old voice in Settings."
            case .duplicateVoice: "This sounds too close to a saved voice. Check your remembered voices in Settings."
            case .expired: "This recording no longer has enough clear speech in memory. Record or import it again."
            case .invalidName: "Use a person’s name with up to 48 characters."
            }
        }
    }

    private let directory: URL
    private var file: URL { directory.appendingPathComponent("eres2net-f1ee61be-v1.json") }
    private var current: UUID?
    private var expiry: Task<Void,Never>?
    private var lockObserver: AnyCancellable?
    @Published private var temporary: [String:VoiceSample] = [:]
    /// The UI needs names and identifiers only. Do not keep profiles loaded.
    struct Person: Identifiable { let id: UUID; let name: String }
    @Published private(set) var people: [Person] = []
    @Published private(set) var unavailable = false

    init(directory: URL) {
        self.directory = directory
        #if os(iOS)
        lockObserver = NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.begin(nil)
                    self?.people.removeAll()
                }
            }
        #endif
    }

    func begin(_ meeting: UUID?) {
        expiry?.cancel()
        expiry = nil
        current = meeting
        temporary.removeAll()
    }

    func discardTemp(for id: UUID) {
        if id == current { begin(nil) }
    }

    func receive(_ samples: [String:VoiceSample], for id: UUID) {
        guard id == current, !Task.isCancelled else { return }
        temporary = VoiceMatching.unambiguous(samples)
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15 * 60)) } catch { return }
            self?.discardTemp(for: id)
        }
    }

    func matches(for id: UUID, eligible: Set<String>) -> [String:String] {
        guard id == current else { return [:] }
        temporary = temporary.filter { eligible.contains($0.key) }
        guard !temporary.isEmpty, let profiles = try? load() else { return [:] }
        return VoiceMatching.matches(temporary, profiles: profiles)
    }

    func canRemember(_ speaker: String, meeting: UUID, verifiedTurns: Set<String>) -> Bool {
        guard current == meeting, let sample = temporary[speaker] else { return false }
        return sample.turnIDs.isSubset(of: verifiedTurns)
    }

    /// The only enrollment path. No call to this method on a normal alias edit,
    /// import, automatic match or spoken self-introduction.
    func remember(_ speaker: String, meeting: UUID, verifiedTurns: Set<String>, name: String) throws {
        guard canRemember(speaker, meeting: meeting, verifiedTurns: verifiedTurns),
              let sample = temporary[speaker] else { throw Problem.expired }
        var profiles = try load()
        let clean = try checkedName(name, among: profiles)
        guard !profiles.contains(where: { VoiceSample.cosine($0.vector, sample.centroid) >= VoiceMatching.matchThreshold })
        else { throw Problem.duplicateVoice }
        profiles.append(RememberedVoice(name: clean, sample: sample))
        try save(profiles)
        temporary[speaker] = nil
    }

    func rename(_ id: UUID, to value: String) throws {
        var profiles = try load()
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw Problem.storage }
        profiles[index].name = try checkedName(value, among: profiles.filter { $0.id != id })
        try save(profiles)
    }

    func forget(_ id: UUID) throws {
        try save(load().filter { $0.id != id })
    }

    func forgetAll() throws { try save([]) }

    func refresh() {
        do { display(try load()) } catch {
            people = []
            unavailable = true
        }
    }

    private func display(_ profiles: [RememberedVoice]) {
        unavailable = false
        people = profiles.map { Person(id: $0.id, name: $0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func checkedName(_ name: String, among profiles: [RememberedVoice]) throws -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 48, clean.contains(where: \.isLetter),
              clean.rangeOfCharacter(from: .controlCharacters) == nil,
              !["unknown", "unidentified", "speaker unconfirmed"].contains(clean.lowercased()),
              clean.range(of: #"^speaker\s*\d+$"#, options: [.regularExpression, .caseInsensitive]) == nil
        else { throw Problem.invalidName }
        guard !profiles.contains(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame })
        else { throw Problem.duplicateName }
        return clean
    }

    private func load() throws -> [RememberedVoice] {
        do {
            let data = try Data(contentsOf: file)
            let profiles = try JSONDecoder().decode([RememberedVoice].self, from: data)
            guard profiles.allSatisfy({
                $0.vector.count == 512 && abs(VoiceSample.cosine($0.vector, $0.vector) - 1) < 0.001
            }) else { throw Problem.storage }
            return profiles
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        } catch { throw Problem.storage }
    }

    private func save(_ profiles: [RememberedVoice]) throws {
        let manager = FileManager.default
        do {
            if profiles.isEmpty {
                do { try manager.removeItem(at: file) }
                catch let error as CocoaError where error.code == .fileNoSuchFile { }
            } else {
                var directory = self.directory
                var attributes: [FileAttributeKey:Any] = [.posixPermissions: 0o700]
                var options: Data.WritingOptions = [.atomic]
                #if os(iOS)
                attributes[.protectionKey] = FileProtectionType.complete
                options.insert(.completeFileProtection)
                #endif
                try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
                var flags = URLResourceValues()
                flags.isExcludedFromBackup = true
                try directory.setResourceValues(flags)
                try JSONEncoder().encode(profiles).write(to: file, options: options)
            }
            display(profiles)
        } catch { throw Problem.storage }
    }
}
