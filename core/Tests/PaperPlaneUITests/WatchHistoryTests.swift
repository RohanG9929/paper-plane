import Foundation
import PaperPlaneCore
import Testing
@testable import PaperPlaneUI

@MainActor
struct WatchHistoryTests {
    static func entry(_ name: String = "Film.mkv", position: Double = 600, duration: Double = 6_000,
                      finished: Bool = false) -> WatchHistory.Entry {
        WatchHistory.Entry(source: .file(URL(fileURLWithPath: "/Movies/\(name)")), title: name, position: position,
                           duration: duration, isFinished: finished)
    }

    /// Not at the very start or end, in a clip, once watched, or when the file is another video now.
    @Test func resumesOnlyWhereItHelps() {
        #expect(Self.entry().resumePosition(in: 6_000) == 600)
        #expect(Self.entry().resumePosition(in: 6_001.5) == 600)
        #expect(Self.entry().resumePosition(in: 5_000) == nil)
        #expect(Self.entry().resumePosition(in: nil) == nil)
        #expect(Self.entry(position: 10).resumePosition(in: 6_000) == nil)
        #expect(Self.entry(position: 5_800).resumePosition(in: 6_000) == nil)
        #expect(Self.entry(finished: true).resumePosition(in: 6_000) == nil)
        #expect(Self.entry(position: 60, duration: 100).resumePosition(in: 100) == nil)
        #expect(Self.entry(position: 120, duration: 140).resumePosition(in: 140) == nil) // 20 s left
    }

    @Test func keepsTheLastFirstOncePerVideo() {
        let history = WatchHistory()
        history.record(Self.entry("A.mkv"))
        history.record(Self.entry("B.mkv"))
        history.record(Self.entry("A.mkv", position: 900))
        #expect(history.entries.map(\.title) == ["A.mkv", "B.mkv"])
        #expect(history.entry(for: .file(URL(fileURLWithPath: "/Movies/./A.mkv")))?.position == 900)
        history.remove(history.entries[0].id)
        #expect(history.entries.map(\.title) == ["B.mkv"])
        for number in 0..<(WatchHistory.limit + 5) {
            history.record(Self.entry("\(number).mkv"))
        }
        #expect(history.entries.count == WatchHistory.limit)
    }

    /// What people watch is private: only they can read the file, and clearing removes it.
    @Test func isKeptInAFileOnlyThisUserCanRead() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pp-history-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Paper Plane/history.json")
        let history = WatchHistory(file: file)
        history.record(Self.entry("A.mkv"))
        history.record(WatchHistory.Entry(source: .link(URL(string: "https://example.com/v")!), title: "V", position: 0, duration: 100,
                                          audio: "track-0-1", subtitle: "track-0-3", subtitleDelay: -1.5))
        await history.flush()
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(WatchHistory(file: file).entries == history.entries)

        history.clear()
        await history.flush()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(WatchHistory(file: file).entries.isEmpty)
    }

    @Test func aDamagedFileStartsAgain() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pp-history-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("{not json".utf8).write(to: file)
        #expect(WatchHistory(file: file).entries.isEmpty)
    }
}
