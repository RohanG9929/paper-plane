import AppKit
import AVFoundation
import Observation
import os
import PaperPlaneCore

/// Choices that apply to every playback, from Settings (spec §4.1).
public struct PlaybackSettings: Equatable, Sendable {
    public var profile: OutputProfile
    /// Draw text subtitles into the picture instead of offering them as tracks, for TVs that
    /// don't show subtitle tracks.
    public var alwaysBurnInSubtitles: Bool
    /// When a file ends with nothing queued, go on to the next episode in its folder.
    public var playsNextEpisode: Bool
    /// Keep what was played and where it was left.
    public var remembersPlayback: Bool

    public init(profile: OutputProfile = .default, alwaysBurnInSubtitles: Bool = false, playsNextEpisode: Bool = true,
                remembersPlayback: Bool = true) {
        self.profile = profile
        self.alwaysBurnInSubtitles = alwaysBurnInSubtitles
        self.playsNextEpisode = playsNextEpisode
        self.remembersPlayback = remembersPlayback
    }
}

/// Where a session starts and what it shows.
public struct StreamRequest: Sendable {
    public var start: Double
    public var audio: TrackRef?
    public var burnIn: SubtitleOption?
    public var subtitles: SubtitleFiles?
    /// Seconds later than their files say to show text subtitles; negative is earlier.
    public var subtitleDelay = 0.0
}

/// Plays one video at a time on the TV: probe → plan → transcode → serve → AVPlayer → AirPlay
/// (spec §4). Seeking outside what's converted and changing tracks start a new session
/// (spec §4.2); see PlaybackController+Sessions.swift.
@MainActor @Observable
public final class PlaybackController {
    /// What the controller needs from the outside world, so tests can stand in for it.
    public struct Environment: Sendable {
        /// ffmpeg and ffprobe, or nil when missing.
        public var tools: @Sendable () -> ToolPaths?
        /// The address the stream server listens on, or nil when the Mac is offline.
        public var host: @Sendable () -> String?
        public var folders: SessionFolders
        public var settings: @Sendable () -> PlaybackSettings
        public var probe: @Sendable (StreamPipeline, ResolvedInput) async throws -> PlaybackMedia
        public var extractSubtitles: @Sendable (StreamPipeline, PlaybackMedia) async throws -> SubtitleFiles
        /// Plan → transcode → serve.
        public var startStream: @Sendable (StreamPipeline, PlaybackMedia, StreamRequest) async throws -> ServedStream
        /// A JPEG for the artwork.
        public var thumbnail: @Sendable (ToolPaths, URL, Double?) async -> Data?
        /// Bytes free where the sessions are.
        public var freeSpace: @Sendable () -> Int64?
        /// Saves a failure's details for a bug report and says where.
        public var saveLog: @Sendable (String, any Error) -> URL?
        /// Asks yt-dlp for a page's video: the page, the site's cookie, a title until it names one.
        public var resolvePage: @Sendable (URL, String?, String) async throws -> ResolvedPage
        /// Updates yt-dlp now; whether a newer copy was installed.
        public var updateYtDlp: @Sendable () async throws -> Bool
        /// Updates yt-dlp if a day has passed since the last check.
        public var updateYtDlpIfDue: @Sendable () async -> Bool
        /// Runs yt-dlp once, so the first link doesn't wait for macOS to check it.
        public var warmUpYtDlp: @Sendable () async -> Void
        /// The episode after a file, in its folder.
        public var nextEpisode: @Sendable (URL) async -> URL?

        public init(
            tools: @escaping @Sendable () -> ToolPaths?, host: @escaping @Sendable () -> String?,
            folders: SessionFolders = .standard,
            settings: @escaping @Sendable () -> PlaybackSettings = { PlaybackSettings() },
            probe: @escaping @Sendable (StreamPipeline, ResolvedInput) async throws -> PlaybackMedia
                = { try await $0.probe($1) },
            extractSubtitles: @escaping @Sendable (StreamPipeline, PlaybackMedia) async throws -> SubtitleFiles
                = { try await $0.extractSubtitles($1) },
            startStream: @escaping @Sendable (StreamPipeline, PlaybackMedia, StreamRequest) async throws -> ServedStream
                = { pipeline, media, request in
                    try await pipeline.start(media, at: request.start, audio: request.audio, burnIn: request.burnIn,
                                             subtitles: request.subtitles, subtitleDelay: request.subtitleDelay)
                },
            thumbnail: @escaping @Sendable (ToolPaths, URL, Double?) async -> Data? = { tools, url, duration in
                await Thumbnail.jpeg(tools: tools, input: .init(url: url), at: Thumbnail.moment(duration: duration))
            },
            freeSpace: (@Sendable () -> Int64?)? = nil,
            saveLog: @escaping @Sendable (String, any Error) -> URL? = { FailureLog.save(message: $0, error: $1) },
            resolvePage: @escaping @Sendable (URL, String?, String) async throws -> ResolvedPage = { _, _, _ in
                throw YtDlpFailure.missing
            },
            updateYtDlp: @escaping @Sendable () async throws -> Bool = { false },
            updateYtDlpIfDue: @escaping @Sendable () async -> Bool = { false },
            warmUpYtDlp: @escaping @Sendable () async -> Void = {},
            nextEpisode: @escaping @Sendable (URL) async -> URL? = { NextEpisode.after($0) }
        ) {
            self.tools = tools
            self.host = host
            self.folders = folders
            self.settings = settings
            self.probe = probe
            self.extractSubtitles = extractSubtitles
            self.startStream = startStream
            self.thumbnail = thumbnail
            self.freeSpace = freeSpace ?? { DiskSpace.available(at: folders.root) }
            self.saveLog = saveLog
            self.resolvePage = resolvePage
            self.updateYtDlp = updateYtDlp
            self.updateYtDlpIfDue = updateYtDlpIfDue
            self.warmUpYtDlp = warmUpYtDlp
            self.nextEpisode = nextEpisode
        }

        /// The app's own: the ffmpeg and yt-dlp in its bundle and the Mac's LAN address. Only a
        /// development build (`fallsBackToInstalledFFmpeg`) may use an ffmpeg or yt-dlp from PATH or
        /// Homebrew instead: a release must never run whatever happens to be installed under that
        /// name. yt-dlp updates itself from GitHub unless `updatesYtDlp` is off.
        public static func live(bundleURL: URL, fallsBackToInstalledFFmpeg: Bool, updatesYtDlp: Bool,
                                settings: @escaping @Sendable () -> PlaybackSettings,
                                copies: YtDlpCopies? = nil) -> Environment {
            let copies = copies ?? .standard(bundle: bundleURL, fallsBackToInstalled: fallsBackToInstalledFFmpeg)
            let updater = YtDlpUpdater.standard(copies: copies)
            let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Paper Plane/yt-dlp", isDirectory: true)
            let tools: @Sendable () -> ToolPaths? = {
                ToolPaths.inBundle(at: bundleURL) ?? (fallsBackToInstalledFFmpeg ? ToolPaths.locate() : nil)
            }
            return Environment(
                tools: tools,
                host: { LANAddress.current() },
                settings: settings,
                resolvePage: { page, cookie, title in
                    guard let copy = copies.current() else { throw YtDlpFailure.missing }
                    return try await YtDlp.resolve(page: page, cookie: cookie, executable: copy.executable,
                                                   cacheFolder: cache, ffmpeg: tools()?.ffmpeg,
                                                   deno: ToolPaths.deno(inBundle: bundleURL), fallbackTitle: title)
                },
                updateYtDlp: { updatesYtDlp ? try await updater.updateAfterFailure() : false },
                updateYtDlpIfDue: { updatesYtDlp ? await updater.updateIfDue() : false },
                warmUpYtDlp: {
                    if let copy = copies.current() {
                        await YtDlp.warmUp(executable: copy.executable)
                    }
                })
        }
    }

    public enum Phase: Equatable {
        case idle
        case preparing
        /// Loaded but held paused until a TV is chosen. With no TV, AVPlayer would play on the
        /// Mac (docs/sony-test-results.md, rows 8 and 9).
        case waitingForTV
        case onTV
        case failed(String)
    }

    /// Whether to seek to the start once the TV takes over, in case it began at a growing
    /// playlist's live edge (docs/sony-test-results.md, row 7a and the Plan 2 re-test).
    static let seeksToStartOnTV = true

    public let player = AVPlayer()
    public private(set) var phase = Phase.idle {
        didSet { updateSleep() }
    }
    public private(set) var title: String?
    public private(set) var detail = ""
    public private(set) var isPaused = true {
        didSet { updateSleep() }
    }
    public internal(set) var movieTime = 0.0
    public private(set) var duration: Double?
    /// A web stream with no end (spec §5.3): nothing to seek in.
    public var isLive: Bool {
        isWeb && duration == nil
    }
    /// From the browser rather than a file: read through the web proxy, and its conversion never
    /// rested (addendum M3-16).
    var isWeb: Bool {
        media?.input.isWeb ?? false
    }
    /// ffmpeg's only way to the web for the current video (security review, Plan 4).
    @ObservationIgnored var proxy: WebProxy?
    /// Where the current video came from, which says what to do when the site stops it.
    @ObservationIgnored var origin = VideoOrigin.file
    /// How far the conversion has got, in movie time.
    public internal(set) var convertedEnd: Double?
    public private(set) var artwork: NSImage?
    public private(set) var tvWentAway = false
    public private(set) var showsWelcome: Bool
    /// Whether the remote still explains how to choose the TV: until one has been chosen once.
    public private(set) var showsTVHelp: Bool
    /// A passing message, such as "that file isn't a video". Playback carries on underneath.
    public private(set) var notice: String?
    /// The video's audio tracks and its subtitles (tracks and sidecar files).
    public internal(set) var audioTracks: [AudioTrack] = []
    public internal(set) var subtitleOptions: [SubtitleOption] = []
    /// The same, named for the menus once per video (names take locale lookups).
    public internal(set) var audioChoices: [RemoteState.Choice] = []
    public internal(set) var subtitleChoices: [RemoteState.Choice] = []
    /// The chosen audio track; nil until a session has started.
    public internal(set) var audio: TrackRef?
    /// The chosen subtitles' `SubtitleOption.id`; nil when off.
    public internal(set) var subtitle: String?
    /// Set while a new session starts for a seek or a track change: "Moving to 1:02:03…".
    public internal(set) var loading: String?
    /// How much later than their file says the text subtitles show, in seconds; negative is earlier.
    public internal(set) var subtitleDelay = 0.0
    /// The videos waiting their turn. They stay when what's playing is stopped or replaced.
    public internal(set) var upNext: [QueueItem] = []
    /// The episode after the playing file, which plays when the queue is empty.
    public internal(set) var nextEpisode: QueueItem?
    /// The video went on from where it was left, and the notice saying so is still up.
    public private(set) var offersStartOver = false
    /// What was played before, and where it was left.
    public let history: WatchHistory
    /// The saved details of the last failure, for Show Log.
    public private(set) var failureLog: URL?
    public var volume = 1.0 {
        didSet { player.volume = Float(volume) }
    }
    /// How long a notice stays up.
    @ObservationIgnored var noticeDuration = Duration.seconds(6)

    @ObservationIgnored let environment: Environment
    @ObservationIgnored private let welcomeSeen: @MainActor () -> Void
    @ObservationIgnored private let tvChosen: @MainActor () -> Void
    /// Whether the user paused, as opposed to AVPlayer pausing as the TV dropped out.
    @ObservationIgnored var userPaused = false
    @ObservationIgnored var media: PlaybackMedia?
    @ObservationIgnored var stream: ServedStream?
    /// What's playing, when it can be opened again.
    @ObservationIgnored var source: VideoSource?
    /// It has been on a TV: there's something to remember.
    @ObservationIgnored var hasPlayed = false
    @ObservationIgnored var lastRemembered = ContinuousClock.now
    /// Ends the video in a moment (`endIfDue`).
    @ObservationIgnored var ending: Task<Void, Never>?
    /// The TV has got going on this session, so being back at its start means it stopped.
    @ObservationIgnored var hasMoved = false
    /// It has played to its end.
    @ObservationIgnored var hasEnded = false
    /// The site stopped sending it, so its end isn't the film's.
    @ObservationIgnored var stoppedPartWay = false
    @ObservationIgnored var prepared: PreparedVideo?
    /// The text subtitles as WebVTT, once converted.
    @ObservationIgnored var subtitleFiles: SubtitleFiles?
    /// Whether the converting is over, whatever came of it.
    @ObservationIgnored var subtitlesAreRead = false
    /// The subtitles a session was started for because they came late.
    @ObservationIgnored var lateSubtitles: String?
    /// Waits for the last of several nudges.
    @ObservationIgnored var movingSubtitles: Task<Void, Never>?
    @ObservationIgnored var extracting: Task<SubtitleFiles?, Never>?
    @ObservationIgnored private var starting: Task<PlayReply, Never>?
    /// A new session for a seek or a track change. Work for a playback or session that has
    /// been replaced finds its task cancelled.
    @ObservationIgnored var restarting: Task<Void, Never>?
    /// While a seek's new session starts: where it goes. The old session plays on meanwhile,
    /// so the clock and the converted-video window leave it alone.
    @ObservationIgnored var seekTarget: Double?
    /// The session being started has other tracks, so going back to the old one won't do.
    @ObservationIgnored var changesTracks = false
    /// Where a seek within the session is heading, until the TV gets there or `until` passes. The
    /// player reports the old position meanwhile, which another skip mustn't count from.
    @ObservationIgnored var heading: (target: Double, until: ContinuousClock.Instant)?
    /// Free space as last asked, which takes milliseconds.
    @ObservationIgnored var freeSpaceChecked: (at: ContinuousClock.Instant, bytes: Int64)?
    /// Finishes once every stream stopped and every start cancelled so far has cleaned up.
    @ObservationIgnored private var cleanup: Task<Void, Never>?
    @ObservationIgnored var watchingEvents: Task<Void, Never>?
    /// The current session's segments still on disk, and its conversion state.
    @ObservationIgnored var segments: [SegmentWindow.Segment] = []
    @ObservationIgnored var conversionPaused = false
    @ObservationIgnored var conversionFinished = false
    @ObservationIgnored var warnedAboutSpace = false
    /// Whether the player opens each session's media playlist instead of its master, for the
    /// rest of this video: once the Mac's player has refused the master because the Mac's
    /// display can't show it (HDR, with an SDR monitor as the main display).
    @ObservationIgnored var opensMediaPlaylist = false
    @ObservationIgnored private var hidingNotice: Task<Void, Never>?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// Watch the current item for the player refusing it or stalling for good.
    @ObservationIgnored private var itemStatus: NSKeyValueObservation?
    @ObservationIgnored private var itemFailure: (any NSObjectProtocol)?
    @ObservationIgnored private var itemEnd: (any NSObjectProtocol)?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private let sleep = SleepAssertion()
    @ObservationIgnored let log = Logger(subsystem: "dev.paperplane.app", category: "playback")

    /// `showsWelcome` is whether the one-time explainer is still due; `welcomeSeen` is called
    /// once it has been dismissed, to remember that. Likewise `showsTVHelp` and `tvChosen`, for
    /// the hint on choosing the TV.
    public init(environment: Environment, showsWelcome: Bool, welcomeSeen: @escaping @MainActor () -> Void,
                showsTVHelp: Bool = true, tvChosen: @escaping @MainActor () -> Void = {},
                history: WatchHistory = WatchHistory()) {
        self.environment = environment
        self.history = history
        self.showsWelcome = showsWelcome
        self.welcomeSeen = welcomeSeen
        self.showsTVHelp = showsTVHelp
        self.tvChosen = tvChosen
        player.allowsExternalPlayback = true
        // Subtitles are off unless chosen, whatever the Mac's caption settings say.
        player.appliesMediaSelectionCriteriaAutomatically = false
        observations = [
            player.observe(\.isExternalPlaybackActive) { [weak self] _, _ in
                Task { @MainActor in self?.externalPlaybackChanged() }
            },
            player.observe(\.timeControlStatus) { [weak self] player, _ in
                let paused = player.timeControlStatus == .paused
                Task { @MainActor in
                    self?.isPaused = paused
                    if paused {
                        self?.stoppedByItself()
                    }
                }
            },
        ]
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) {
            [weak self] time in
            MainActor.assumeIsolated { self?.timeChanged(time) }
        }
    }

    // MARK: - State for the UI

    public var isActive: Bool {
        switch phase {
        case .preparing, .waitingForTV, .onTV: true
        case .idle, .failed: false
        }
    }

    /// Whether the Mac is being kept awake (spec §6): while the TV plays.
    var preventsSleep: Bool {
        sleep.isHeld
    }

    // MARK: - Commands

    /// Plays the first video among `urls`, else the first web link (dragged from a browser),
    /// replacing whatever is playing. The others play after it, before anything already queued.
    /// With neither among them, what's playing carries on and a notice says why nothing happened.
    public func play(_ urls: [URL]) {
        dismissWelcome()
        let items = Self.items(in: urls)
        if let item = items.first {
            upNext.insert(contentsOf: items.dropFirst(), at: 0)
            open(item, keeping: nil)
        } else if let first = urls.first {
            show(notice: "“\(first.lastPathComponent)” isn't a video file.")
        }
    }

    /// Plays `item` from where it was left, straight away if it has been got ready. `preference` is
    /// the languages chosen for the episode before it.
    func open(_ item: QueueItem, keeping preference: TrackPreference?) {
        // Taken before begin() stops the current video, and with it anything else got ready.
        let prepared = prepared?.item.source == item.source ? prepared : nil
        if prepared != nil {
            self.prepared = nil
        }
        switch item.source {
        case .file(let url):
            begin(title: item.title, from: .file, source: item.source) {
                await self.start(.file(url), at: nil, keeping: preference, ready: await prepared?.ready?.value)
            }
        case .link(let url):
            if let input = Links.direct(url) {
                begin(title: item.title, from: .link, source: item.source) { await self.start(input, at: nil) }
            } else {
                begin(title: item.title, from: .link, source: item.source) {
                    await self.start(page: url, cookie: nil, title: item.title, at: nil, known: await prepared?.page?.value)
                }
            }
        }
    }

    /// Plays a copied link (Milestone 4, decision 11): straight from a playlist or video file, or
    /// a page through yt-dlp. With no link in `text`, what's playing carries on and a notice says so.
    public func playLink(_ text: String?) {
        dismissWelcome()
        guard let url = Links.webLink(in: text) else {
            show(notice: "Copy a link to a video first, then choose Play Copied Link.")
            return
        }
        open(QueueItem(.link(url)), keeping: nil)
    }

    /// Plays a video sent from the browser (spec §5.3), `startAt` seconds in, and answers once
    /// it's ready for the TV or with why it can't play, so the browser pauses only when Paper
    /// Plane has it. A page goes to yt-dlp first, whatever the site, as a copied link does; one
    /// it can't make a video of fails with why.
    public func play(_ request: PlayRequest) async -> PlayReply {
        if let refusal = Self.refusal(of: request) {
            return .failed(refusal)
        }
        switch request.source {
        case .stream(let url, let format, let headers):
            let input = ResolvedInput(inputs: [.init(url: url, headers: headers, manifest: format.manifest)], title: request.title)
            return await begin(title: input.title, from: .browser) { await self.start(input, at: request.startAt) }.value
        case .page(let url, let headers):
            // Only a YouTube page's cookie reaches yt-dlp. The button can try any site now, so a
            // non-YouTube page's cookie is withheld here (defence in depth).
            let cookie = Links.isYouTubePage(url) ? headers["Cookie"] : nil
            return await begin(title: request.title, from: .browser) {
                await self.start(page: url, cookie: cookie, title: request.title, at: request.startAt)
            }.value
        }
    }

    /// Why Paper Plane won't play what the browser sent, or nil when it will: every stream, and
    /// every page, since the toolbar button can try any site. What can't be played fails when it's
    /// tried.
    public static func refusal(of request: PlayRequest) -> String? {
        switch request.source {
        case .stream, .page: nil
        }
    }

    /// Replaces whatever is playing with what `start` starts, titled `title` until it knows better.
    @discardableResult
    private func begin(title: String, from origin: VideoOrigin, source: VideoSource? = nil,
                       _ start: @escaping @MainActor () async -> PlayReply) -> Task<PlayReply, Never> {
        dismissWelcome()
        dismissNotice()
        // Keep the player's current item until the new video's replaces it (in load()). Clearing it
        // to nil ends external playback and releases the AirPlay route, which AVFoundation doesn't
        // re-acquire for the next item, so the TV already chosen would have to be picked again
        // (docs/sony-test-results.md, row 9). Swapping one item straight for another keeps the route.
        stop(keepingPlayerItem: true)
        self.title = title
        self.origin = origin
        self.source = source
        phase = .preparing
        let task = Task { await start() }
        starting = task
        return task
    }

    public func togglePause() {
        guard phase == .onTV else { return }
        userPaused = !isPaused
        if userPaused {
            player.pause()
            remember()
        } else if hasEnded, !isLive {
            seek(toMovieTime: 0) // again from the beginning
        } else {
            player.play()
        }
    }

    /// Stops what's playing and returns to idle, releasing the AirPlay route: the next video has
    /// its TV picked again. `begin()` keeps the route instead (`keepingPlayerItem`).
    public func stop() {
        stop(keepingPlayerItem: false)
    }

    /// `keepingPlayerItem` leaves the player's current item in place so external playback — and so
    /// the chosen TV — carries to the next video, which replaces the item directly. It's set only
    /// by `begin()`, where another video is about to take over.
    private func stop(keepingPlayerItem: Bool) {
        remember()
        discardPrepared()
        ending?.cancel()
        ending = nil
        movingSubtitles?.cancel()
        movingSubtitles = nil
        // A cancelled start or session change cleans up after itself (stopping ffmpeg, deleting
        // its folder); a stream has to be stopped, and converted subtitles deleted. Either way
        // shutDown() waits for it.
        let (starting, restarting, stream, extracting, proxy) = (starting, restarting, stream, extracting, proxy)
        starting?.cancel()
        restarting?.cancel()
        extracting?.cancel()
        if starting != nil || restarting != nil || stream != nil || extracting != nil || proxy != nil {
            afterwards {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        await stream?.stop()
                        proxy?.stop() // once ffmpeg, which reads through it, has stopped
                    }
                    group.addTask { _ = await starting?.value }
                    group.addTask { await restarting?.value }
                    group.addTask { await extracting?.value?.remove() }
                }
            }
        }
        self.starting = nil
        self.restarting = nil
        self.stream = nil
        self.extracting = nil
        self.proxy = nil
        media = nil
        source = nil
        hasPlayed = false
        hasEnded = false
        stoppedPartWay = false
        nextEpisode = nil
        subtitleFiles = nil
        subtitlesAreRead = false
        lateSubtitles = nil
        subtitleDelay = 0
        watchingEvents?.cancel()
        watchingEvents = nil
        player.pause()
        observeItem(nil)
        if !keepingPlayerItem {
            player.replaceCurrentItem(with: nil)
        }
        title = nil
        detail = ""
        artwork = nil
        phase = .idle
        movieTime = 0
        duration = nil
        convertedEnd = nil
        tvWentAway = false
        userPaused = false
        audioTracks = []
        subtitleOptions = []
        audioChoices = []
        subtitleChoices = []
        audio = nil
        subtitle = nil
        loading = nil
        seekTarget = nil
        changesTracks = false
        heading = nil
        failureLog = nil
        segments = []
        conversionPaused = false
        conversionFinished = false
        warnedAboutSpace = false
        opensMediaPlaylist = false
    }

    public func dismissWelcome() {
        guard showsWelcome else { return }
        showsWelcome = false
        welcomeSeen()
    }

    public func dismissNotice() {
        hidingNotice?.cancel()
        hidingNotice = nil
        notice = nil
        offersStartOver = false
    }

    func show(notice message: String, offeringStartOver: Bool = false) {
        hidingNotice?.cancel()
        notice = message
        offersStartOver = offeringStartOver
        let duration = offeringStartOver ? noticeDuration * 2 : noticeDuration
        hidingNotice = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.notice = nil
            self?.offersStartOver = false
        }
    }

    /// Stops what's playing and waits, before the app quits, until every ffmpeg this controller
    /// started has exited and every session folder is deleted.
    public func shutDown() async {
        stop()
        await cleanup?.value
        await history.flush()
    }

    /// Runs `work` after the cleanup already queued; shutDown() waits for all of it.
    func afterwards(_ work: @escaping @Sendable () async -> Void) {
        let earlier = cleanup
        cleanup = Task {
            await work()
            await earlier?.value
        }
    }

    // MARK: - Starting

    /// Probes `input` and starts its first session `startAt` seconds in, or for nil where it was
    /// left (at the live edge for a live stream). Returns the browser's answer: ok once the video
    /// waits for the TV. `ready` is what was done of this in advance.
    private func start(_ input: ResolvedInput, at startAt: Double?, keeping preference: TrackPreference? = nil,
                       ready: PreparedVideo.Ready? = nil) async -> PlayReply {
        // Whatever of it isn't taken over below is cleaned up.
        var unused = ready
        defer {
            if let unused {
                afterwards { await unused.discard() }
            }
        }
        do {
            let pipeline = try self.pipeline()
            var input = input
            if input.isWeb {
                // ffmpeg reads the site through the proxy, never directly (security review, Plan 4).
                let proxy = try await WebProxy.start(serving: input)
                guard !Task.isCancelled else {
                    proxy.stop()
                    return replaced
                }
                self.proxy = proxy
                input = proxy.input
            }
            try Task.checkCancellation()
            let media = if let ready { ready.media } else { try await environment.probe(pipeline, input) }
            try Task.checkCancellation()
            self.media = media
            duration = media.info.duration
            detail = Self.detail(for: media.info)
            audioTracks = media.info.audio
            subtitleOptions = media.subtitles
            audioChoices = zip(media.info.audio, TrackNames.unique(media.info.audio.map(\.displayName)))
                .map { RemoteState.Choice(id: $0.ref.id, name: $1) }
            subtitleChoices = media.subtitles.map {
                RemoteState.Choice(id: $0.id, name: media.subtitleNames[$0.id] ?? $0.displayName)
            }
            if let files = unused?.subtitleFiles {
                unused?.subtitleFiles = nil
                subtitleFiles = files
                subtitlesAreRead = true
                extracting = Task { files } // stop() deletes them
            } else {
                startExtractingSubtitles(media, with: pipeline)
            }
            let opening = Self.opening(media, startAt: startAt, entry: source.flatMap { history.entry(for: $0) },
                                       preference: preference)
            audio = opening.audio
            subtitle = opening.subtitle
            subtitleDelay = opening.subtitleDelay
            findNextEpisode()
            let stream: ServedStream
            if let ready, ready.opening == opening, ready.settings == environment.settings(), let prepared = unused?.stream {
                unused?.stream = nil
                stream = prepared
                stream.session.resume()
            } else {
                // (A live stream starts at its live edge whatever this says: see request(at:).)
                stream = try await environment.startStream(pipeline, media, try await request(at: playable(opening.start)))
            }
            guard !Task.isCancelled else {
                await stream.stop()
                return replaced
            }
            adopt(stream)
            phase = .waitingForTV
            externalPlaybackChanged()
            if opening.isResumed {
                show(notice: "Resumed from \(TimeText.clock(opening.start)).", offeringStartOver: true)
            }
            networkChanged() // in case the address changed while this started
            addLateSubtitles()
            // A web stream's artwork would mean fetching more from the site than playing needs.
            if !input.isWeb, let url = input.inputs.first?.url,
               let jpeg = await environment.thumbnail(pipeline.tools, url, duration), self.stream === stream {
                artwork = NSImage(data: jpeg)
            }
            return .ok
        } catch {
            return failedToStart(input.title, error)
        }
    }

    /// The answer, and the remote's message, for a start that ran into `error`.
    private func failedToStart(_ title: String, _ error: any Error) -> PlayReply {
        // stop() or a newer play() took over: whatever this start ran into, it is no longer this
        // controller's business, and acting on it would stop the newer video.
        guard !Task.isCancelled, !(error is CancellationError) else { return replaced }
        log.error("Couldn't play \(title, privacy: .private): \(String(describing: error), privacy: .private)")
        let message = proxy?.blockedUnsafeManifest == true ? PlaybackError.unsafeStream
            : proxy?.siteIsLimiting == true ? PlaybackError.siteLimiting
            : proxy?.siteSendsOnlyPictures == true ? PlaybackError.onlyPictures
            : PlaybackError.message(for: error, origin: origin)
        fail(message, error: error)
        return .failed(message)
    }

    /// Asks yt-dlp for `page`'s video, then starts it.
    private func start(page: URL, cookie: String?, title: String, at startAt: Double?,
                       known: ResolvedPage? = nil) async -> PlayReply {
        let resolved: ResolvedPage
        do {
            // With no network there's nothing to ask (and the TV couldn't reach the Mac anyway).
            guard environment.host() != nil else { throw PlaybackError.offline }
            resolved = if let known { known } else { try await resolve(page, cookie: cookie, title: title) }
            try Task.checkCancellation()
        } catch {
            return failedToStart(title, error)
        }
        self.title = resolved.input.title
        return await start(resolved.input, at: startAt ?? resolved.startTime)
    }

    /// yt-dlp, and once more if it failed and an update brought a newer one (spec §6). A newer
    /// yt-dlp won't reach a site that doesn't answer, make a link to something that isn't a video
    /// into one, or bring Deno.
    private func resolve(_ page: URL, cookie: String?, title: String) async throws -> ResolvedPage {
        do {
            return try await environment.resolvePage(page, cookie, title)
        } catch let failure as YtDlpFailure
                    where ![.timedOut, .unreachable, .unsupported, .needsJavaScriptRuntime].contains(failure) {
            guard (try? await environment.updateYtDlp()) == true else { throw failure }
            try Task.checkCancellation()
            return try await environment.resolvePage(page, cookie, title)
        }
    }

    /// Has yt-dlp ready for the first link, and updates it if a day has passed since the last check
    /// (spec §5.3).
    public func prepareYtDlp() async {
        await environment.warmUpYtDlp()
        if await environment.updateYtDlpIfDue() {
            await environment.warmUpYtDlp()
        }
    }

    /// The answer for a start that stop() or a newer video cancelled.
    private var replaced: PlayReply {
        .failed(phase == .idle ? "Stopped in Paper Plane." : "Another video took its place.")
    }

    /// A pipeline with the current tools, address and settings.
    func pipeline() throws -> StreamPipeline {
        try pipeline(traffic: proxy?.traffic)
    }

    /// The same for another video, whose downloads aren't this one's.
    func pipeline(traffic: TVTraffic?) throws -> StreamPipeline {
        guard let tools = environment.tools() else { throw PlaybackError.noFFmpeg }
        guard let host = environment.host() else { throw PlaybackError.offline }
        var pipeline = StreamPipeline(tools: tools, folders: environment.folders, profile: environment.settings().profile,
                                      host: host)
        pipeline.traffic = traffic
        return pipeline
    }

    /// Converts the text subtitles in the background; sessions started afterwards offer them. A
    /// web stream's would mean downloading all of it to read them.
    private func startExtractingSubtitles(_ media: PlaybackMedia, with pipeline: StreamPipeline) {
        guard media.subtitles.contains(where: \.isText), !media.input.isWeb else { return }
        let environment = environment
        extracting = Task { [weak self] in
            let files = try? await environment.extractSubtitles(pipeline, media)
            if !Task.isCancelled { // stop() cancels it along with its playback
                self?.subtitleFiles = files
                self?.subtitlesAreRead = true
                self?.addLateSubtitles()
            }
            return files
        }
    }

    /// Makes `stream` the one playing: its item goes to the player and its events are watched.
    func adopt(_ stream: ServedStream) {
        // What people watch is private: names, paths and URLs never go to the log in the clear.
        log.info("Serving \(stream.title, privacy: .private) at \(stream.url.absoluteString, privacy: .private)")
        self.stream = stream
        audio = stream.plan.audio
        movieTime = stream.session.offset + stream.session.startPosition
        changesTracks = false
        hasEnded = false
        stoppedPartWay = false
        hasMoved = false
        // Until the TV has found it, it reports the beginning of the session.
        heading = stream.session.startPosition > 0 ? (movieTime, .now + .seconds(10)) : nil
        convertedEnd = nil
        segments = []
        conversionPaused = false
        conversionFinished = false
        watchingEvents?.cancel()
        watchingEvents = Task { await watch(stream.session) }
        load(stream)
    }

    /// Gives the player `stream`'s master playlist, or its media playlist once the Mac's display
    /// has refused a master.
    private func load(_ stream: ServedStream) {
        proxy?.traffic.expectFetch()
        let item = AVPlayerItem(url: opensMediaPlaylist ? stream.mediaPlaylistURL : stream.url)
        observeItem(item)
        player.replaceCurrentItem(with: item)
        applySubtitleSelection()
    }

    /// Stops everything, keeping the title, and shows `message`. With the error behind it, its
    /// details are saved for Show Log.
    func fail(_ message: String, error: (any Error)? = nil) {
        let name = title
        stop()
        title = name
        phase = .failed(message)
        if let error, !(error is PlaybackError) {
            failureLog = environment.saveLog(message, error)
        }
    }

    private func watch(_ session: TranscodeSession) async {
        for await event in session.events {
            switch event {
            case .segment(let index, let end):
                let start = segments.last?.end ?? (convertedEnd.map { $0 - session.offset } ?? 0)
                segments.append(SegmentWindow.Segment(index: index, start: start, end: end))
                convertedEnd = session.offset + end
                // Check on each segment too: copying converts minutes in a second, faster than
                // the playback clock ticks.
                manageWindow()
            case .finished:
                conversionFinished = true
                if proxy?.siteRefused == true {
                    // ffmpeg skipped what the site refused and stopped there.
                    showSiteStoppedPartWay()
                } else {
                    convertedEnd = duration ?? convertedEnd
                }
            case .failed(let message):
                log.error("ffmpeg failed: \(message, privacy: .private)")
                if proxy?.blockedUnsafeManifest == true {
                    fail(PlaybackError.unsafeStream)
                } else if proxy?.siteRefused == true, !isLive, !segments.isEmpty {
                    // ffmpeg 9.1 crashes when the last segment is refused, where others finish
                    // early. What it converted is as good to watch either way.
                    session.endStream()
                    conversionFinished = true
                    showSiteStoppedPartWay()
                } else {
                    let stopped = ConversionStopped(message: message)
                    fail(PlaybackError.message(for: stopped, origin: origin), error: stopped)
                }
            }
        }
    }

    private func showSiteStoppedPartWay() {
        stoppedPartWay = true
        guard proxy?.siteIsLimiting != true else {
            show(notice: "The site stopped sending this video part-way through: it's had too many requests. Try again later for the rest.")
            return
        }
        show(notice: "The site stopped sending this video part-way through. \(origin.again.capitalizedFirst) for the rest.")
    }

    private static func detail(for media: MediaInfo) -> String {
        let video = media.video.first
        let hdr: String? = switch video?.hdr {
        case .pq: "HDR10"
        case .hlg: "HLG"
        case nil: nil
        }
        return MediaSummary.text(width: video?.width, height: video?.height, hdr: hdr, duration: media.duration)
    }

    // MARK: - Player

    /// `active` overrides the player's own `isExternalPlaybackActive`, for tests: nothing but a
    /// real AirPlay TV can set it.
    func externalPlaybackChanged(active: Bool? = nil) {
        let active = active ?? player.isExternalPlaybackActive
        log.info("External playback active: \(active), phase: \(String(describing: self.phase), privacy: .private)")
        if active {
            guard phase == .waitingForTV else { return }
            phase = .onTV
            hasPlayed = true
            if showsTVHelp {
                showsTVHelp = false
                tvChosen()
            }
            let resumesPaused = tvWentAway && userPaused
            tvWentAway = false
            proxy?.traffic.expectFetch()
            guard !resumesPaused else { return } // the user had paused it before the TV dropped out
            player.play()
            if Self.seeksToStartOnTV, let session = stream?.session, movieTime <= session.offset + session.startPosition + 1 {
                // Don't wait for the completion handler: over AirPlay it reports finished == false
                // even when the TV did seek (docs/sony-test-results.md, row 7b).
                seekToStart(of: session)
            }
        } else if phase == .onTV {
            // The TV went away. Never carry on playing on the Mac.
            player.pause()
            remember()
            tvWentAway = true
            phase = .waitingForTV
        }
    }

    /// Fails with a plain message when the player refuses `item` or can't play on, instead of
    /// waiting for a TV forever. nil stops watching.
    private func observeItem(_ item: AVPlayerItem?) {
        itemStatus = nil
        if let itemFailure {
            NotificationCenter.default.removeObserver(itemFailure)
        }
        itemFailure = nil
        if let itemEnd {
            NotificationCenter.default.removeObserver(itemEnd)
        }
        itemEnd = nil
        guard let item else { return }
        itemEnd = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem === item else { return }
                self.playedOut()
            }
        }
        itemStatus = item.observe(\.status) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let error = item.error
            Task { @MainActor in self?.playerFailed(item, error: error) }
        }
        itemFailure = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? any Error
            MainActor.assumeIsolated { self?.playerFailed(item, error: error) }
        }
    }

    /// The player refused `item` or couldn't play on, for `error`. A master playlist the Mac's
    /// display refused gives way to the media playlist; anything else ends the video.
    func playerFailed(_ item: AVPlayerItem, error: (any Error)?) {
        guard player.currentItem === item else { return }
        if (error as? AVError)?.code == .noCompatibleAlternatesForExternalDisplay, !opensMediaPlaylist, let stream {
            // AVFoundation judges the master's variants by the Mac's display, which may not show
            // HDR (-11868), though the TV can. The media playlist leaves it nothing to judge.
            log.info("The Mac's display refused the master playlist; opening the media playlist")
            opensMediaPlaylist = true
            if let shown = subtitle.flatMap(subtitleOption), shown.isText, stream.plan.burnIn == nil {
                restart(at: nil, loading: "Adding subtitles…") // drawn in: see burnsIn(_:)
            } else {
                load(stream)
            }
            return
        }
        let reason = String(describing: error)
        log.error("The player failed: \(reason, privacy: .private)")
        fail("Paper Plane couldn't play this video. Try another file.", error: PlayerFailed(reason: reason))
    }

    func timeChanged(_ time: CMTime) {
        guard let stream, phase == .onTV, seekTarget == nil, time.isNumeric else { return }
        let reached = stream.session.offset + time.seconds
        if let heading, abs(reached - heading.target) > 3, ContinuousClock.now < heading.until {
            return
        }
        if hasMoved, heading == nil, time.seconds < 0.5, movieTime - reached > 2, !conversionFinished,
           let listedEnd, listedEnd - movieTime < 2 {
            return ranDry() // it's back at the start because it stopped
        }
        if player.rate > 0, reached > stream.session.offset + stream.session.startPosition + 0.5 {
            hasMoved = true
        }
        heading = nil
        movieTime = reached
        manageWindow()
        prepareNextIfDue()
        endIfDue()
        if !isPaused, ContinuousClock.now - lastRemembered > .seconds(5) {
            remember() // in case the Mac loses power
        }
    }

    private func updateSleep() {
        sleep.hold(phase == .onTV && !isPaused)
    }
}

/// AVFoundation refused the stream or couldn't play on, for Show Log.
struct PlayerFailed: Error, CustomStringConvertible {
    var reason: String
    var description: String { "The player stopped: \(reason)" }
}

/// ffmpeg failed after the video started playing. `message` is its redacted stderr.
struct ConversionStopped: Error, CustomStringConvertible {
    var message: String
    var description: String { "ffmpeg stopped part-way through:\n\(message)" }
}

/// Where a video came from, which says what to do when its site stops it.
enum VideoOrigin {
    case file
    /// Sent from the browser's toolbar button.
    case browser
    /// A copied or dropped link.
    case link

    /// How to get the video again, in a sentence's own words.
    var again: String {
        switch self {
        case .file: "open the video again"
        case .browser: "reload the page, then click Paper Plane again"
        case .link: "choose Play Copied Link again"
        }
    }
}

extension String {
    /// "Reload the page…" from "reload the page…".
    var capitalizedFirst: String {
        prefix(1).uppercased() + dropFirst()
    }
}

enum PlaybackError: Error {
    case noFFmpeg
    case offline

    /// A site refusing a web stream (spec §6): its link has expired, so the page or the link has
    /// to be fetched again.
    static func siteStopped(_ origin: VideoOrigin) -> String {
        "The site stopped the stream — \(origin.again)."
    }

    /// The server answers every segment with a tiny picture.
    static let onlyPictures = "This server isn't sending the video itself. If the page offers another server, try that one."

    /// The site answered "too many requests". A fresh link wouldn't help.
    static let siteLimiting = "The site has had too many requests and wants a break. Try again later, or try another server on the page."

    /// A manifest the proxy couldn't make safe for ffmpeg — an address that would leave the proxy,
    /// or one it couldn't verify (a DTD, or XML it can't parse). Not the site's fault to retry
    /// around, and not always malice, so the message is a plain safety stop without pinning a cause.
    static var unsafeStream: String {
        "Paper Plane blocked this video's stream as a safety precaution."
    }

    /// A plain-language message for the remote. A video from the web isn't a file to try again.
    static func message(for error: any Error, origin: VideoOrigin = .file) -> String {
        let fromTheWeb = origin != .file
        return switch error {
        case let stopped as ConversionStopped:
            SiteRefusal.isRefusal(stderr: stopped.message) ? siteStopped(origin) : "Converting the video stopped part-way through."
        case _ where SiteRefusal.isRefusal(error): siteStopped(origin)
        case PlaybackError.noFFmpeg: "Paper Plane's video converter is missing. Reinstall Paper Plane."
        case PlaybackError.offline: "Your Mac isn't on a network, so the TV can't reach it. Connect to your network and try again."
        case YtDlpFailure.missing: "Paper Plane's YouTube helper is missing. Reinstall Paper Plane."
        case YtDlpFailure.unsupported: "Paper Plane didn't find a video at this link."
        case YtDlpFailure.noPlayableFormat: "Paper Plane can't play this site's kind of stream yet."
        case YtDlpFailure.timedOut: "The site took too long to answer. Try again."
        case YtDlpFailure.unreachable: "Paper Plane couldn't reach the site. Check your connection, then try again."
        case YtDlpFailure.needsJavaScriptRuntime:
            "YouTube has changed how it sends videos, and this copy of Paper Plane can't follow. Get the latest version, then try again."
        case YtDlpFailure.failed(let reason?, _): "Paper Plane couldn't get this video: \(reason)"
        case YtDlpFailure.failed: "Paper Plane couldn't get this video from the page."
        case MediaProbeError.protectedContent: "This video is protected, so Paper Plane can't play it."
        case PlanError.noVideoTrack: fromTheWeb ? "This stream has no video." : "This file has no video."
        // The site answered, but with nothing that plays: the same link won't do better next time.
        case TranscodeError.notReadyInTime where fromTheWeb, TranscodeError.ffmpegFailed where fromTheWeb:
            "Paper Plane couldn't get this video from the site. If the page offers another server, try that one."
        case is MediaProbeError where fromTheWeb, is TranscodeError where fromTheWeb:
            "Paper Plane couldn't get this video from the site. \(origin.again.capitalizedFirst)."
        case is MediaProbeError: "Paper Plane couldn't read this file. It may be damaged or not a video."
        case is TranscodeError: "Paper Plane couldn't convert this video. Try another file."
        default: "Something went wrong. Try again, or choose another video." // the details are in Show Log
        }
    }
}
