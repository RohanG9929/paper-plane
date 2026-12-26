import Foundation
import Observation
import PaperPlaneCore

/// Something Paper Plane can open again: a file, or a link that was pasted or dropped. Videos sent
/// from the browser are neither, so nothing about them is ever remembered.
public enum VideoSource: Codable, Hashable, Sendable {
    case file(URL)
    case link(URL)

    /// The same for the same file or link, whenever it's opened.
    public var id: String {
        switch self {
        case .file(let url): "file:" + url.standardizedFileURL.path
        case .link(let url): url.absoluteString
        }
    }
}

/// Where each video was left and which tracks it had, so it goes on from there. Kept in one small
/// file that only this user can read, and nowhere else.
@MainActor @Observable
public final class WatchHistory {
    public struct Entry: Codable, Equatable, Identifiable, Sendable {
        public var source: VideoSource
        public var title: String
        /// Movie time, in seconds.
        public var position: Double
        public var duration: Double
        /// Watched to the end, so it starts over next time.
        public var isFinished = false
        /// The audio's and subtitles' ids; nil subtitles are off.
        public var audio: String?
        public var subtitle: String?
        public var subtitleDelay = 0.0
        public var playedAt = Date.now

        public var id: String { source.id }

        /// Where to go on from, in a video `length` seconds long: nowhere near either end, in a
        /// short clip, or when the file has become another video.
        public func resumePosition(in length: Double?) -> Double? {
            guard let length, !isFinished, abs(length - duration) <= 2, length >= 120, position >= 15,
                  position < length * 0.95, length - position > 30
            else { return nil }
            return position
        }

        /// How much of it has been watched, from 0 to 1.
        public var fraction: Double {
            isFinished ? 1 : RemoteState.fraction(of: position, in: duration)
        }
    }

    /// The last first.
    public private(set) var entries: [Entry] = []

    static let limit = 100
    @ObservationIgnored private let file: URL?
    /// Writes go one after another, off the main thread.
    @ObservationIgnored private let writing = DispatchQueue(label: "dev.paperplane.history", qos: .utility)

    /// The app's own.
    public static var standardFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Paper Plane/history.json")
    }

    /// With no `file`, it's remembered only while the app runs.
    public init(file: URL? = nil) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file) {
            // One that can't be read is started again: it's a convenience, not worth an error.
            entries = (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
        }
    }

    public func entry(for source: VideoSource) -> Entry? {
        entries.first { $0.id == source.id }
    }

    public func record(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)
        entries.removeLast(max(entries.count - Self.limit, 0))
        save()
    }

    public func remove(_ id: String) {
        guard entries.contains(where: { $0.id == id }) else { return }
        entries.removeAll { $0.id == id }
        save()
    }

    public func clear() {
        guard !entries.isEmpty else { return }
        entries = []
        save()
    }

    /// Waits until everything recorded so far is on disk.
    func flush() async {
        await withCheckedContinuation { done in
            writing.async { done.resume() }
        }
    }

    private func save() {
        guard let file else { return }
        let entries = entries
        writing.async {
            guard !entries.isEmpty else {
                try? FileManager.default.removeItem(at: file)
                return
            }
            guard let data = try? JSONEncoder().encode(entries) else { return }
            let files = FileManager.default
            try? files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            // What people watch is private: the file is never readable by anyone else, even while
            // it's being written.
            let new = file.appendingPathExtension("new")
            try? files.removeItem(at: new)
            guard files.createFile(atPath: new.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
            if rename(new.path, file.path) != 0 {
                try? files.removeItem(at: new)
            }
        }
    }
}
