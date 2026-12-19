// Offline whole-library export. Compile alongside the same product sources as Buddy Notes.
// No network, speech model, keychain or application singleton is consulted.
import Foundation
import Darwin

@MainActor
enum LibrarySnapshot {
    typealias Failure = MeetingProjection.Failure
    typealias Report = MeetingProjection.Report
    static func export(_ directory: URL, to output: URL) throws -> Report {
        let folder = directory.standardizedFileURL.resolvingSymlinksInPath()
        let tasks = folder.deletingLastPathComponent().appendingPathComponent("BuddyBetaTasks",isDirectory:true)
        let target = output.standardizedFileURL
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath()
        guard target.pathExtension.lowercased() == "json",
              ![folder,tasks].contains(where:{ parent.path == $0.path || parent.path.hasPrefix($0.path+"/") })
        else { throw Failure.output }
        // An explicitly present empty directory is a valid empty library.
        // Reject unknown files, including hidden files and nested folders.
        let files = try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
        guard files.count <= 2_000 else { throw Failure.limit }
        for file in files {
            let meta = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
            guard file.pathExtension == "json", UUID(uuidString:file.deletingPathExtension().lastPathComponent) != nil,
                  meta.isRegularFile == true, meta.isSymbolicLink != true else { throw Failure.source }
        }
        let loaded = try MeetingHistory(directory:folder,localNotes:true).records()
        guard loaded.unreadable == 0, files.count == loaded.items.count,
              Set(loaded.items.map(\.id)).count == files.count else { throw Failure.source }
        var report = Report()
        report.taskLedgerPresent = FileManager.default.fileExists(atPath:tasks.appendingPathComponent("state-v1.json").path)
        let ledger = BetaTaskState(directory:tasks)
        let entries = try loaded.items.sorted { $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date }
            .map { try MeetingProjection.meeting($0,ledger:ledger,report:&report) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        let data = try encoder.encode(BetaExchange.Snapshot(meetings:entries))
        guard data.count <= 64 * 1024 * 1024 else { throw Failure.limit }
        report.bytes = data.count
        // Write with owner-only permissions before replacing the destination.
        let stage = parent.appendingPathComponent(".library-\(UUID().uuidString).tmp")
        let mask = umask(0o077)
        defer { umask(mask) }
        do {
            try data.write(to:stage,options:.withoutOverwriting)
            guard chmod(stage.path,0o600) == 0, rename(stage.path,target.path) == 0 else {
                try? FileManager.default.removeItem(at:stage)
                throw Failure.output
            }
        } catch { throw Failure.output }
        return report
    }
}

#if !LIBRARY_SNAPSHOT_TESTS
@main enum LibraryCLI {
    @MainActor static func main() {
        do {
            guard CommandLine.arguments.count == 3 else { throw LibrarySnapshot.Failure.arguments }
            let report = try LibrarySnapshot.export(URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true),
                                                    to:URL(fileURLWithPath:CommandLine.arguments[2]))
            print(String(decoding:try JSONEncoder().encode(report),as:UTF8.self))
        } catch {
            let message = (error as? LibrarySnapshot.Failure) ?? .source
            FileHandle.standardError.write(Data((message.rawValue+"\n").utf8))
            exit(1)
        }
    }
}
#endif
