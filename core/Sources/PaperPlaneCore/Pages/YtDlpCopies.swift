import Foundation

/// A yt-dlp release: `2026.10.09`, or `2026.10.09.1` for a later one the same day.
public struct YtDlpVersion: Comparable, Sendable, CustomStringConvertible {
    /// The tag exactly as released, since it names the release's folder.
    public let description: String
    private let parts: [Int]

    /// Only a version, digit for digit: it becomes part of a download address.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.wholeMatch(of: /[0-9]{4}\.[0-9]{2}\.[0-9]{2}(\.[0-9]{1,6})?/) != nil else { return nil }
        description = trimmed
        parts = trimmed.split(separator: ".").compactMap { Int($0) }
    }

    public static func < (lhs: YtDlpVersion, rhs: YtDlpVersion) -> Bool {
        lhs.parts.lexicographicallyPrecedes(rhs.parts)
    }

    /// The same release, whatever zeros its text has.
    public static func == (lhs: YtDlpVersion, rhs: YtDlpVersion) -> Bool {
        lhs.parts == rhs.parts
    }
}

/// The copies of yt-dlp Paper Plane may run (Milestone 4, decision 3): the one it ships and the one
/// the updater keeps in Application Support. The newer runs.
///
/// Each is a folder with `yt-dlp_macos` and everything it needs beside it. The single file yt-dlp
/// also comes as unpacks itself each time it runs, which takes longer (4 to 7 seconds) than finding
/// a video does. The shipped folder is among the app's resources, not in `Contents/Helpers/`,
/// where macOS takes everything for code and the app couldn't be signed.
public struct YtDlpCopies: Sendable {
    public struct Copy: Equatable, Sendable {
        public var executable: URL
        /// nil when the copy doesn't say (a development build's, or one installed by Homebrew).
        public var version: YtDlpVersion?
    }

    public var bundle: URL
    /// Holds a folder for each version downloaded, and `yt-dlp.version`, which says which to run.
    public var updatedFolder: URL
    /// Only a development build may run a yt-dlp it didn't ship or download.
    public var fallsBackToInstalled: Bool
    var environment: [String: String]
    var fallbackFolders: [String]

    public init(bundle: URL, updatedFolder: URL, fallsBackToInstalled: Bool,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                fallbackFolders: [String] = ToolPaths.homebrewFolders) {
        self.bundle = bundle
        self.updatedFolder = updatedFolder
        self.fallsBackToInstalled = fallsBackToInstalled
        self.environment = environment
        self.fallbackFolders = fallbackFolders
    }

    /// The app at `bundle`, updates in `~/Library/Application Support/Paper Plane/bin/`.
    public static func standard(bundle: URL, fallsBackToInstalled: Bool) -> YtDlpCopies {
        YtDlpCopies(bundle: bundle,
                    updatedFolder: BrowserHosts.standardApplicationSupport
                        .appendingPathComponent("Paper Plane/bin", isDirectory: true),
                    fallsBackToInstalled: fallsBackToInstalled)
    }

    /// What yt-dlp calls its program.
    static let executableName = "yt-dlp_macos"

    var shipped: Copy? {
        let resources = bundle.appendingPathComponent("Contents/Resources")
        return copy(in: resources.appendingPathComponent("yt-dlp"),
                    version: Self.version(in: resources.appendingPathComponent("yt-dlp.version")))
    }

    var updated: Copy? {
        guard let version = Self.version(in: updatedVersionFile) else { return nil }
        return copy(in: folder(for: version), version: version)
    }

    var updatedVersionFile: URL {
        updatedFolder.appendingPathComponent("yt-dlp.version")
    }

    /// Where the updater puts `version`.
    func folder(for version: YtDlpVersion) -> URL {
        updatedFolder.appendingPathComponent("yt-dlp-\(version)", isDirectory: true)
    }

    /// The copy to run, or nil when there's none.
    public func current() -> Copy? {
        switch (shipped, updated) {
        case let (shipped?, updated?):
            // A copy that doesn't say its version loses; the same version runs from the app.
            guard let newer = updated.version else { return shipped }
            return shipped.version.map { newer > $0 } ?? true ? updated : shipped
        case let (shipped?, nil):
            return shipped
        case let (nil, updated?):
            return updated
        case (nil, nil):
            return fallsBackToInstalled ? installed() : nil
        }
    }

    private func copy(in folder: URL, version: YtDlpVersion?) -> Copy? {
        let executable = folder.appendingPathComponent(Self.executableName)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return Copy(executable: executable, version: version)
    }

    private static func version(in file: URL) -> YtDlpVersion? {
        (try? String(contentsOf: file, encoding: .utf8)).flatMap(YtDlpVersion.init)
    }

    /// One on PATH, then in Homebrew's folders.
    private func installed() -> Copy? {
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + fallbackFolders
        return ToolPaths.find("yt-dlp", in: folders).map { Copy(executable: $0, version: nil) }
    }
}
