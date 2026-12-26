import Foundation

/// Probe → plan → transcode → serve: turns a video into a URL the TV can play (spec §4, steps
/// 2, 4 and 5). A playback probes once, converts its text subtitles once, and starts a new
/// session for each seek outside what's converted and each track change (spec §4.2).
public struct StreamPipeline: Sendable {
    public var tools: ToolPaths
    public var folders: SessionFolders
    public var profile: OutputProfile
    /// The IPv4 address the stream server listens on: `LANAddress.current()` in the app,
    /// `127.0.0.1` in tests.
    public var host: String
    /// How long a web stream may take to get going. One that needs longer for its first seconds
    /// couldn't keep up with playing anyway. A file gets as long as it needs.
    public var webStartLimit = Duration.seconds(45)
    /// A web stream's download, which makes way for the TV: its proxy's `traffic`.
    public var traffic: TVTraffic?

    public init(tools: ToolPaths, folders: SessionFolders = .standard, profile: OutputProfile = .default,
                host: String) {
        self.tools = tools
        self.folders = folders
        self.profile = profile
        self.host = host
    }

    /// What the video contains, and the subtitles beside it (looked for while ffprobe runs, as is
    /// whether the file hides its first frames, which its first session has to know).
    public func probe(_ input: ResolvedInput) async throws -> PlaybackMedia {
        async let sidecars = Self.sidecars(beside: input)
        async let startsHidden = startsHidden(input)
        let info = try await MediaProbe(tools: tools).probe(input)
        // With several video tracks it could be about another one.
        let leadIns = LeadInMemo(startsHidden: info.video.count == 1 ? await startsHidden : nil)
        return PlaybackMedia(input: input, info: info, subtitles: SubtitleOption.all(in: info, sidecars: await sidecars),
                             leadIns: leadIns)
    }

    private func startsHidden(_ input: ResolvedInput) async -> Bool? {
        guard input.inputs.count == 1, input.inputs[0].url.isFileURL else { return nil }
        return try? await Transcoder(tools: tools).startsHidden(input.inputs[0])
    }

    /// How much of a copied file to have ready before the place asked for, so moving back a little
    /// after a jump is instant: up to half a minute, as long as it's read in a moment. None where
    /// it would keep the TV waiting: converted video, the web, and files on another computer.
    static let longestLead = 30.0
    static let leadBytes = 48_000_000.0

    static func lead(for media: PlaybackMedia, plan: ConversionPlan) -> Double {
        guard case .copy = plan.videoAction, media.input.inputs.count == 1, let url = media.input.inputs.first?.url, url.isFileURL,
              let duration = media.info.duration, duration > 0,
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .volumeIsLocalKey]),
              values.volumeIsLocal == true, let size = values.fileSize, size > 0
        else { return 0 }
        return min(longestLead, leadBytes / (Double(size) / duration))
    }

    /// Only a local file has a folder to look in.
    private static func sidecars(beside input: ResolvedInput) async -> [SidecarSubtitles.File] {
        guard input.inputs.count == 1, input.inputs[0].url.isFileURL else { return [] }
        return await SidecarSubtitles.find(for: input.inputs[0].url)
    }

    /// Converts the text subtitles to WebVTT, in a folder of their own.
    public func extractSubtitles(_ media: PlaybackMedia) async throws -> SubtitleFiles {
        let folder = try folders.create()
        // A web stream's subtitles would mean downloading the whole video to read them.
        guard !media.input.isWeb else {
            return SubtitleFiles(folder: folder, files: [:])
        }
        let files = await SubtitleExtractor(tools: tools).extract(media.subtitles, from: media.input, into: folder)
        return SubtitleFiles(folder: folder, files: files)
    }

    /// Starts a session `start` seconds into the movie with the chosen tracks, and returns once
    /// its first segments are ready and served. It offers every text subtitle in `subtitles`
    /// and burns in `burnIn` (a picture track, or a text one in `subtitles`). Cancelling the
    /// calling task stops everything and deletes the session folder. `subtitleDelay` shows text
    /// subtitles that many seconds later (earlier when negative).
    public func start(_ media: PlaybackMedia, at start: Double = 0, audio: TrackRef? = nil,
                      burnIn: SubtitleOption? = nil, subtitles: SubtitleFiles? = nil,
                      subtitleDelay: Double = 0) async throws -> ServedStream {
        let choice = TrackChoice(audio: audio, burnIn: try burnIn.map { try Self.burnIn($0, subtitles: subtitles) })
        let plan = try ConversionPlanner.plan(media.info, choice: choice, profile: profile)
        let names = media.subtitleNames
        let sessionSubtitles = SessionSubtitles(
            tracks: media.subtitles.compactMap { option in
                guard let file = subtitles?.files[option.id], let name = names[option.id] else { return nil }
                return SessionSubtitles.Track(name: name, language: option.language, isForced: option.isForced,
                                              file: file)
            },
            burnIn: choice.burnIn == .text ? burnIn.flatMap { subtitles?.files[$0.id] } : nil,
            duration: media.info.duration, delay: subtitleDelay)
        let session = try await Transcoder(tools: tools, leadIns: media.leadIns)
            .start(plan, input: media.input, from: start, lead: start > 0 ? Self.lead(for: media, plan: plan) : 0,
                   in: try folders.create(), subtitles: sessionSubtitles, within: media.input.isWeb ? webStartLimit : nil)
        do {
            try Task.checkCancellation()
            let server = try await StreamServer.start(serving: session.folder, on: host, traffic: traffic)
            let offeredNames = names.filter { session.subtitleNames.contains($0.value) }
            return ServedStream(title: media.title, plan: plan, session: session, server: server,
                                subtitleNames: offeredNames, subtitleDelay: subtitleDelay)
        } catch {
            await session.stop()
            throw error
        }
    }

    /// Probes `input` and starts it from the beginning with its default tracks.
    public func start(_ input: ResolvedInput) async throws -> ServedStream {
        try await start(try await probe(input))
    }

    private static func burnIn(_ option: SubtitleOption, subtitles: SubtitleFiles?) throws -> BurnIn {
        switch option.source {
        case .embedded(let ref) where !option.isText:
            return .picture(ref)
        default:
            guard subtitles?.files[option.id] != nil else { throw SubtitleError.notConverted }
            return .text
        }
    }
}

public enum SubtitleError: Error, Equatable {
    /// The text subtitles to burn in couldn't be converted.
    case notConverted
}

/// A video to play: what it contains and the subtitles it offers.
public struct PlaybackMedia: Sendable {
    public let input: ResolvedInput
    public let info: MediaInfo
    /// The file's subtitle tracks, then sidecar `.srt` files.
    public let subtitles: [SubtitleOption]
    /// Each subtitle option's name, by option id: its display name, numbered where two would be
    /// the same. Both the master playlist and the menus use it; the player's options are
    /// matched by it.
    public let subtitleNames: [String: String]
    let leadIns: LeadInMemo

    public init(input: ResolvedInput, info: MediaInfo, subtitles: [SubtitleOption]) {
        self.init(input: input, info: info, subtitles: subtitles, leadIns: LeadInMemo())
    }

    init(input: ResolvedInput, info: MediaInfo, subtitles: [SubtitleOption], leadIns: LeadInMemo) {
        self.leadIns = leadIns
        self.input = input
        self.info = info
        self.subtitles = subtitles
        subtitleNames = Dictionary(uniqueKeysWithValues: zip(subtitles.map(\.id),
                                                             TrackNames.unique(subtitles.map(\.displayName))))
    }

    public var title: String { input.title }
}

/// Text subtitles converted to WebVTT for one playback, by `SubtitleOption.id`.
public struct SubtitleFiles: Sendable {
    public var folder: URL
    public var files: [String: URL]

    public init(folder: URL, files: [String: URL]) {
        self.folder = folder
        self.files = files
    }

    /// Deletes the files, when the playback ends.
    public func remove() {
        try? FileManager.default.removeItem(at: folder)
    }
}

/// A video being converted and served. Call `stop()` when playback ends.
public final class ServedStream: Sendable {
    public let title: String
    public let plan: ConversionPlan
    public let session: TranscodeSession
    public let server: StreamServer
    /// The subtitle tracks this stream offers: their names in the master playlist, which the
    /// player's options show, by `SubtitleOption.id`.
    public let subtitleNames: [String: String]
    /// How much later its text subtitles show than their files say.
    public let subtitleDelay: Double

    init(title: String, plan: ConversionPlan, session: TranscodeSession, server: StreamServer,
         subtitleNames: [String: String] = [:], subtitleDelay: Double = 0) {
        self.title = title
        self.plan = plan
        self.session = session
        self.server = server
        self.subtitleNames = subtitleNames
        self.subtitleDelay = subtitleDelay
    }

    /// What the player opens: the master playlist.
    public var url: URL {
        server.url(for: MasterPlaylist.fileName)
    }

    /// ffmpeg's media playlist: the same video and audio with no subtitle tracks, and nothing
    /// for the player to judge against the Mac's display, which may refuse the master's HDR.
    public var mediaPlaylistURL: URL {
        server.url(for: HLSFileNames.mediaPlaylist)
    }

    /// Stops serving and converting, and deletes the session folder.
    public func stop() async {
        server.stop()
        await session.stop()
    }
}
