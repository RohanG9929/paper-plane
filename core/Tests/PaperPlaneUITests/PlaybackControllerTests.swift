import AVFoundation
import Foundation
import os
import PaperPlaneCore
import Testing
@testable import PaperPlaneUI

/// The controller's decisions, with stand-ins for ffmpeg where timing has to be exact.
@MainActor
struct PlaybackControllerTests {
    static let fakeTools = ToolPaths(ffmpeg: URL(fileURLWithPath: "/usr/bin/true"),
                                     ffprobe: URL(fileURLWithPath: "/usr/bin/true"))

    static func environment(
        tools: ToolPaths? = fakeTools, host: String? = "127.0.0.1",
        saveLog: @escaping @Sendable (String, any Error) -> URL? = { _, _ in nil },
        probe: @escaping @Sendable (StreamPipeline, ResolvedInput) async throws -> PlaybackMedia
    ) -> PlaybackController.Environment {
        PlaybackController.Environment(
            tools: { tools }, host: { host },
            folders: SessionFolders(root: FileManager.default.temporaryDirectory.appendingPathComponent("pp-\(UUID())")),
            probe: probe, thumbnail: { _, _, _ in nil }, saveLog: saveLog)
    }

    /// Waits for a condition the controller reaches asynchronously.
    /// How long `eventually` keeps checking: 5 seconds on a development Mac, 30 on GitHub's
    /// shared runners, where converting even the ten-second test clips can take that long.
    static let eventuallyTries = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == nil ? 100 : 600

    static func eventually(_ condition: @MainActor () async -> Bool) async {
        for _ in 0..<eventuallyTries {
            if await condition() {
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Never finishes on its own: the video stays "preparing" until stopped.
    static let preparesForever: @Sendable (StreamPipeline, ResolvedInput) async throws -> PlaybackMedia = { _, _ in
        try await Task.sleep(for: .seconds(600))
        throw CancellationError()
    }

    @Test func aFailureFromAReplacedVideoDoesNotStopTheNewOne() async throws {
        let environment = Self.environment { pipeline, input in
            guard input.title == "broken" else { return try await Self.preparesForever(pipeline, input) }
            // The broken file's probe fails only after the newer video has taken over.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
            }
            throw MediaProbeError.unreadableOutput
        }
        let controller = PlaybackController(environment: environment, showsWelcome: false, welcomeSeen: {})
        controller.play([URL(fileURLWithPath: "/Movies/broken.mkv")])
        controller.play([URL(fileURLWithPath: "/Movies/good.mkv")])
        try await Task.sleep(for: .milliseconds(300))

        #expect(controller.phase == .preparing)
        #expect(controller.title == "good")
        controller.stop()
    }

    /// Dropping a song on the remote by mistake must not stop the video on the TV.
    @Test func aFileThatIsNotAVideoLeavesPlaybackAloneWithANotice() {
        let controller = PlaybackController(environment: Self.environment(probe: Self.preparesForever),
                                            showsWelcome: false, welcomeSeen: {})
        controller.play([URL(fileURLWithPath: "/Movies/a.mkv")])
        controller.play([URL(fileURLWithPath: "/Music/song.mp3")])
        #expect(controller.phase == .preparing)
        #expect(controller.title == "a")
        #expect(controller.notice == "“song.mp3” isn't a video file.")
        #expect(controller.remoteState.notice == "“song.mp3” isn't a video file.")

        controller.play([URL(fileURLWithPath: "/Movies/b.mkv")])
        #expect(controller.notice == nil)
        controller.stop()
    }

    @Test func aNoticeCanBeDismissedAndGoesAwayOnItsOwn() async {
        let controller = PlaybackController(environment: Self.environment(probe: Self.preparesForever),
                                            showsWelcome: false, welcomeSeen: {})
        controller.play([URL(fileURLWithPath: "/Music/song.mp3")])
        #expect(controller.phase == .idle)
        #expect(controller.title == nil)
        #expect(controller.notice == "“song.mp3” isn't a video file.")
        controller.dismissNotice()
        #expect(controller.notice == nil)

        controller.noticeDuration = .milliseconds(100)
        controller.play([URL(fileURLWithPath: "/Documents/notes.pdf")])
        #expect(controller.notice == "“notes.pdf” isn't a video file.")
        await Self.eventually { controller.notice == nil }
        #expect(controller.notice == nil)
    }

    @Test func explainsMissingFFmpegAndNoNetworkWithoutALog() async {
        let logged = OSAllocatedUnfairLock(initialState: 0)
        let saveLog: @Sendable (String, any Error) -> URL? = { _, _ in
            logged.withLock { $0 += 1 }
            return nil
        }
        let noTools = PlaybackController(
            environment: Self.environment(tools: nil, saveLog: saveLog, probe: Self.preparesForever),
            showsWelcome: false, welcomeSeen: {})
        noTools.play([URL(fileURLWithPath: "/Movies/a.mkv")])
        await Self.eventually { noTools.phase != .preparing }
        #expect(noTools.phase == .failed("Paper Plane's video converter is missing. Reinstall Paper Plane."))

        let offline = PlaybackController(
            environment: Self.environment(host: nil, saveLog: saveLog, probe: Self.preparesForever),
            showsWelcome: false, welcomeSeen: {})
        offline.play([URL(fileURLWithPath: "/Movies/a.mkv")])
        await Self.eventually { offline.phase != .preparing }
        #expect(offline.phase == .failed(
            "Your Mac isn't on a network, so the TV can't reach it. Connect to your network and try again."))
        #expect(logged.withLock { $0 } == 0) // nothing for a bug report: these explain themselves
        #expect(!offline.remoteState.canShowLog)
    }

    @Test func unreadableFilesGetAPlainMessageAndALog() async {
        let log = URL(fileURLWithPath: "/tmp/Paper Plane test.log")
        let saved = OSAllocatedUnfairLock<String?>(initialState: nil)
        let controller = PlaybackController(
            environment: Self.environment(saveLog: { message, _ in
                saved.withLock { $0 = message }
                return log
            }) { _, _ in throw MediaProbeError.ffprobeFailed(status: 1, message: "x") },
            showsWelcome: false, welcomeSeen: {})
        controller.play([URL(fileURLWithPath: "/Movies/a.mkv")])
        await Self.eventually { controller.phase != .preparing }
        #expect(controller.phase == .failed("Paper Plane couldn't read this file. It may be damaged or not a video."))
        #expect(controller.title == "a")
        #expect(controller.failureLog == log)
        #expect(controller.remoteState.canShowLog)
        #expect(saved.withLock { $0 } == "Paper Plane couldn't read this file. It may be damaged or not a video.")

        controller.stop()
        #expect(!controller.remoteState.canShowLog)
    }

    /// A release build uses only the ffmpeg it ships, never whatever is on PATH; a development
    /// build without one falls back to Homebrew's.
    @Test func onlyADevelopmentBuildFallsBackToAnInstalledFFmpeg() {
        let bundleWithoutFFmpeg = FileManager.default.temporaryDirectory.appendingPathComponent("NoHelpers-\(UUID()).app")
        let release = PlaybackController.Environment.live(bundleURL: bundleWithoutFFmpeg, fallsBackToInstalledFFmpeg: false,
                                                          updatesYtDlp: false, settings: { PlaybackSettings() })
        #expect(release.tools() == nil)
        let development = PlaybackController.Environment.live(bundleURL: bundleWithoutFFmpeg,
                                                              fallsBackToInstalledFFmpeg: true, updatesYtDlp: false,
                                                              settings: { PlaybackSettings() })
        #expect(development.tools() == ToolPaths.locate())
    }

    /// A release with no yt-dlp of its own and none downloaded says so; it never runs one from PATH.
    @Test func aReleaseWithoutYtDlpSaysItsMissing() async throws {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("NoHelpers-\(UUID()).app")
        let copies = YtDlpCopies(bundle: bundle, updatedFolder: bundle.appendingPathComponent("bin"), fallsBackToInstalled: false,
                                 environment: ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin"])
        let environment = PlaybackController.Environment.live(bundleURL: bundle, fallsBackToInstalledFFmpeg: false,
                                                              updatesYtDlp: false, settings: { PlaybackSettings() },
                                                              copies: copies)
        await #expect(throws: YtDlpFailure.missing) {
            try await environment.resolvePage(URL(string: "https://www.youtube.com/watch?v=1")!, nil, "Tab")
        }
    }

    /// With updates off (the check scripts), a check never reaches GitHub.
    @Test func ytDlpUpdatesCanBeTurnedOff() async throws {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("NoHelpers-\(UUID()).app")
        let environment = PlaybackController.Environment.live(bundleURL: bundle, fallsBackToInstalledFFmpeg: false,
                                                              updatesYtDlp: false, settings: { PlaybackSettings() })
        #expect(try await environment.updateYtDlp() == false)
        #expect(await environment.updateYtDlpIfDue() == false)
    }

    /// The bundled ffmpeg reads DASH (built with libxml2), so a DASH stream from the browser is
    /// played like an HLS one, not turned away.
    @Test func aDashStreamIsNoLongerRefused() throws {
        let url = URL(string: "https://cdn.example/v/manifest.mpd")!
        for format in ["dash", "hls", "progressive"] {
            let request = try BrowserPlaybackTests.request(url, format: format)
            #expect(PlaybackController.refusal(of: request) == nil, "\(format)")
        }
    }

    /// What the controller hands ffmpeg for a stream from the browser: the manifest's kind
    /// survives the web proxy, so ffmpeg is told what it's reading.
    @Test func aDashStreamFromTheBrowserReachesFFmpegAsDash() async throws {
        let probed = OSAllocatedUnfairLock<[ResolvedInput.Input]>(initialState: [])
        let environment = Self.environment { _, input in
            probed.withLock { $0 += input.inputs }
            throw MediaProbeError.unreadableOutput
        }
        let controller = PlaybackController(environment: environment, showsWelcome: false, welcomeSeen: {})
        let reply = await controller.play(try BrowserPlaybackTests.request(
            URL(string: "https://cdn.example/v/manifest.mpd")!, format: "dash"))
        #expect(reply != .failed("Paper Plane can't play this site's kind of stream (DASH) yet."))
        #expect(probed.withLock { $0.map(\.manifest) } == [.dash])
        let input = try #require(probed.withLock { $0.first })
        #expect(input.url.host() == "127.0.0.1") // read through the proxy, never the site itself
        #expect(!input.ffmpegOptions.contains("-extension_picky"))
        controller.stop()
    }

    @Test func openingAVideoRemembersTheWelcomeWasSeen() {
        var seen = 0
        let controller = PlaybackController(environment: Self.environment(probe: Self.preparesForever),
                                            showsWelcome: true, welcomeSeen: { seen += 1 })
        controller.play([URL(fileURLWithPath: "/Movies/a.mkv")])
        #expect(!controller.showsWelcome)
        #expect(seen == 1)
        controller.stop()
    }
}

/// The controller with the real pipeline on the loopback address. Only a real AirPlay TV can
/// switch external playback on, so the tests tell the controller directly.
@MainActor
@Suite(.enabled(if: UITestMedia.available, "Needs ffmpeg (brew install ffmpeg) and scripts/make-test-media.sh"), .takesTurns)
struct PlaybackControllerMediaTests {
    static func environment(
        host: @escaping @Sendable () -> String? = { "127.0.0.1" },
        settings: PlaybackSettings = PlaybackSettings(),
        freeSpace: @escaping @Sendable () -> Int64? = { 100_000_000_000 },
        extractSubtitles: @escaping @Sendable (StreamPipeline, PlaybackMedia) async throws -> SubtitleFiles
            = { try await $0.extractSubtitles($1) },
        startStream: @escaping @Sendable (StreamPipeline, PlaybackMedia, StreamRequest) async throws -> ServedStream
            = { pipeline, media, request in
                try await pipeline.start(media, at: request.start, audio: request.audio, burnIn: request.burnIn,
                                         subtitles: request.subtitles, subtitleDelay: request.subtitleDelay)
            },
        saveLog: @escaping @Sendable (String, any Error) -> URL? = { _, _ in nil }
    ) throws -> PlaybackController.Environment {
        let tools = try #require(ToolPaths.locate())
        return PlaybackController.Environment(
            tools: { tools }, host: host,
            folders: SessionFolders(root: FileManager.default.temporaryDirectory.appendingPathComponent("pp-\(UUID())")),
            settings: { settings }, extractSubtitles: extractSubtitles, startStream: startStream, freeSpace: freeSpace,
            saveLog: saveLog)
    }

    /// Waits without heeding cancellation, as ffmpeg's own shutdown does.
    static func uncancellableDelay(_ seconds: Double) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { continuation.resume() }
        }
    }

    /// A controller holding `file` ready for a TV.
    private func readyController(_ file: URL = UITestMedia.file("h264_aac.mp4"),
                                 environment: PlaybackController.Environment? = nil) async throws -> PlaybackController {
        let controller = PlaybackController(environment: try environment ?? Self.environment(), showsWelcome: false,
                                            welcomeSeen: {})
        controller.player.isMuted = true
        controller.play([file])
        await PlaybackControllerTests.eventually { controller.phase != .preparing }
        try #require(controller.phase == .waitingForTV)
        return controller
    }

    /// A controller playing `file` "on the TV", with all of it converted.
    private func playingController(_ file: URL = UITestMedia.file("h264_aac.mp4"),
                                   environment: PlaybackController.Environment? = nil) async throws
        -> PlaybackController {
        let controller = try await readyController(file, environment: environment)
        controller.externalPlaybackChanged(active: true)
        await PlaybackControllerTests.eventually { controller.conversionFinished && !controller.isPaused }
        try #require(controller.conversionFinished)
        return controller
    }

    @Test func holdsTheVideoUntilATVTakesOverAndKeepsTheMacAwakeWhileItPlays() async throws {
        let controller = try await readyController()
        try await Task.sleep(for: .milliseconds(300))
        #expect(controller.player.rate == 0) // nothing plays on the Mac
        #expect(controller.duration.map { abs($0 - 10) < 0.5 } == true)
        #expect(controller.detail == "720p · 10 s")
        #expect(!controller.preventsSleep)

        controller.externalPlaybackChanged(active: true)
        #expect(controller.phase == .onTV)
        #expect(controller.player.rate > 0)
        await PlaybackControllerTests.eventually { controller.preventsSleep }
        #expect(controller.preventsSleep)
        controller.togglePause()
        await PlaybackControllerTests.eventually { !controller.preventsSleep }
        #expect(!controller.preventsSleep)
        await controller.shutDown()
    }

    /// The "choose your TV" box shows until a TV has been chosen once (design audit, move 2).
    @Test func theTVHintGoesOnceATVHasBeenChosen() async throws {
        var chosen = 0
        let controller = PlaybackController(environment: try Self.environment(), showsWelcome: false, welcomeSeen: {},
                                            showsTVHelp: true, tvChosen: { chosen += 1 })
        controller.player.isMuted = true
        controller.play([UITestMedia.file("h264_aac.mp4")])
        await PlaybackControllerTests.eventually { controller.phase == .waitingForTV }
        #expect(controller.remoteState.showsTVHelp)
        controller.externalPlaybackChanged(active: true)
        #expect(!controller.remoteState.showsTVHelp)
        controller.externalPlaybackChanged(active: false)
        controller.externalPlaybackChanged(active: true)
        #expect(chosen == 1)
        await controller.shutDown()
    }

    @Test func aTVThatDropsOutPausesAndResumesTheWayItWas() async throws {
        let controller = try await readyController()
        controller.externalPlaybackChanged(active: true)
        await PlaybackControllerTests.eventually { !controller.isPaused }
        controller.togglePause()
        await PlaybackControllerTests.eventually { controller.isPaused }

        controller.externalPlaybackChanged(active: false)
        #expect(controller.phase == .waitingForTV)
        #expect(controller.tvWentAway)
        #expect(controller.player.rate == 0)

        controller.externalPlaybackChanged(active: true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(controller.phase == .onTV)
        #expect(controller.player.rate == 0, "it was paused before the TV dropped, so it stays paused")
        await controller.shutDown()
    }

    /// Starting another video — a new one, or the same page again, as the browser extension
    /// sends — must keep the already-chosen TV. The player's item is swapped straight to the next
    /// one, never cleared to nil in between: clearing it ends external playback and drops the
    /// AirPlay route, so the new video would sit at "Choose your TV to start" until the TV was
    /// picked again. The route itself needs a real TV; this covers the lifecycle decision that
    /// used to drop it.
    @Test func aSecondVideoKeepsTheChosenTVInsteadOfClearingThePlayer() async throws {
        let controller = try await readyController()
        controller.externalPlaybackChanged(active: true)
        #expect(controller.phase == .onTV)
        let firstItem = try #require(controller.player.currentItem)

        controller.play([UITestMedia.file("h264_aac.mp4")]) // the extension sends another video
        #expect(controller.phase == .preparing)
        #expect(controller.player.currentItem === firstItem, "the item is kept so the AirPlay route survives")

        await PlaybackControllerTests.eventually { controller.phase != .preparing }
        #expect(controller.phase == .waitingForTV) // no real TV in the test, so it can't flip to .onTV
        let secondItem = try #require(controller.player.currentItem) // swapped in place, never to nil
        #expect(secondItem !== firstItem)
        await controller.shutDown()
    }

    /// AVPlayer may pause by itself as the TV drops out, before the controller hears of it.
    /// That isn't the user pausing, so playback resumes when the TV is back.
    @Test func aTVThatDropsOutWhilePlayingResumesPlaying() async throws {
        let controller = try await readyController()
        controller.externalPlaybackChanged(active: true)
        await PlaybackControllerTests.eventually { !controller.isPaused }
        controller.player.pause() // the player, not the user
        await PlaybackControllerTests.eventually { controller.isPaused }

        controller.externalPlaybackChanged(active: false)
        controller.externalPlaybackChanged(active: true)
        await PlaybackControllerTests.eventually { !controller.isPaused }
        #expect(controller.player.rate > 0)
        await controller.shutDown()
    }

    /// A stream the Mac's player refuses (here an HDR master playlist with no FRAME-RATE, which
    /// AVFoundation rejects) ends in a plain message instead of waiting for a TV forever.
    @Test func aStreamThePlayerRefusesEndsInAPlainMessage() async throws {
        let logged = OSAllocatedUnfairLock<String?>(initialState: nil)
        let environment = try Self.environment(startStream: { pipeline, media, request in
            let stream = try await pipeline.start(media, at: request.start)
            let master = stream.session.folder.appendingPathComponent("master.m3u8")
            let refused = try String(contentsOf: master, encoding: .utf8)
                .replacingOccurrences(of: "FRAME-RATE=30.000,", with: "")
                .replacingOccurrences(of: "VIDEO-RANGE=SDR", with: "VIDEO-RANGE=PQ")
            try refused.write(to: master, atomically: true, encoding: .utf8)
            return stream
        }, saveLog: { message, error in
            logged.withLock { $0 = "\(message) | \(error)" }
            return URL(fileURLWithPath: "/tmp/log.txt")
        })
        let controller = PlaybackController(environment: environment, showsWelcome: false, welcomeSeen: {})
        controller.player.isMuted = true
        controller.play([UITestMedia.file("h264_aac.mp4")])
        await PlaybackControllerTests.eventually {
            if case .failed = controller.phase { true } else { false }
        }
        #expect(controller.phase == .failed("Paper Plane couldn't play this video. Try another file."))
        #expect(controller.title == "h264_aac")
        // Show Log has the player's reason, for a bug report.
        #expect(controller.remoteState.canShowLog)
        #expect(logged.withLock { $0 }?.contains("The player stopped") == true)
        await controller.shutDown()
    }

    /// A Mac whose display can't show HDR refuses an HDR master playlist (-11868), though the TV
    /// could play it. Whatever the Mac's displays, the video must wait for the TV, ready to play.
    @Test func anHDRVideoWaitsForTheTVWhateverTheMacsDisplays() async throws {
        let controller = try await readyController(UITestMedia.file("hevc_hdr10_aac.mkv"))
        await PlaybackControllerTests.eventually { controller.player.currentItem?.status == .readyToPlay }
        #expect(controller.player.currentItem?.status == .readyToPlay)
        #expect(controller.phase == .waitingForTV)
        await controller.shutDown()
    }

    /// Only some displays make AVFoundation refuse a master playlist, so these tests hand the
    /// controller the refusal themselves.
    static let refusedForTheDisplay = AVError(.noCompatibleAlternatesForExternalDisplay)

    /// The playlist the player has open: "master.m3u8", or "index.m3u8" once the Mac's display
    /// refused the master.
    private static func playlist(_ controller: PlaybackController) -> String? {
        (controller.player.currentItem?.asset as? AVURLAsset)?.url.lastPathComponent
    }

    /// A master playlist the Mac's display refuses gives way to the media playlist, for the rest
    /// of the video; the media playlist refused too ends in the plain message. The next video
    /// starts from its master again.
    @Test func aMasterPlaylistTheDisplayRefusesGivesWayToTheMediaPlaylist() async throws {
        let controller = try await readyController()
        #expect(Self.playlist(controller) == "master.m3u8")
        controller.playerFailed(try #require(controller.player.currentItem), error: Self.refusedForTheDisplay)
        #expect(controller.phase == .waitingForTV)
        #expect(Self.playlist(controller) == "index.m3u8")
        await PlaybackControllerTests.eventually { controller.player.currentItem?.status == .readyToPlay }
        #expect(controller.player.currentItem?.status == .readyToPlay)

        controller.externalPlaybackChanged(active: true)
        controller.restart(at: 6, loading: "Moving to 0:06…")
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(abs(Self.sessionStart(controller) - 6) < 0.05)
        #expect(Self.playlist(controller) == "index.m3u8")

        controller.playerFailed(try #require(controller.player.currentItem), error: Self.refusedForTheDisplay)
        #expect(controller.phase == .failed("Paper Plane couldn't play this video. Try another file."))

        controller.play([UITestMedia.file("h264_aac.mp4")])
        await PlaybackControllerTests.eventually { controller.phase == .waitingForTV }
        #expect(Self.playlist(controller) == "master.m3u8")
        await controller.shutDown()
    }

    /// The media playlist has no subtitle tracks, so once the player has it, text subtitles are
    /// drawn into the picture: those chosen afterwards, and forced ones already on.
    @Test(.enabled("Needs an ffmpeg built with libass, like the bundled one") {
        await UITestMedia.ffmpegHasFilter("subtitles")
    })
    func withTheMediaPlaylistTextSubtitlesAreDrawnIntoThePicture() async throws {
        let controller = try await readyController(UITestMedia.file("h264_ac3_51.mkv"))
        controller.playerFailed(try #require(controller.player.currentItem), error: Self.refusedForTheDisplay)
        controller.externalPlaybackChanged(active: true)
        controller.selectSubtitle("track-0-2")
        #expect(controller.remoteState.status == "Adding subtitles…")
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(controller.stream?.plan.burnIn == .text)
        #expect(Self.playlist(controller) == "index.m3u8")
        await controller.shutDown()

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pp-forced-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("Film.mp4")
        try FileManager.default.createSymbolicLink(at: movie, withDestinationURL: UITestMedia.file("h264_aac.mp4"))
        try FileManager.default.copyItem(at: UITestMedia.file("sample.srt"),
                                         to: folder.appendingPathComponent("Film.en.forced.srt"))
        let forced = try await readyController(movie)
        #expect(forced.stream?.plan.burnIn == nil) // a subtitle track in the master playlist
        forced.playerFailed(try #require(forced.player.currentItem), error: Self.refusedForTheDisplay)
        #expect(forced.loading == "Adding subtitles…")
        await PlaybackControllerTests.eventually { forced.loading == nil }
        #expect(forced.stream?.plan.burnIn == .text)
        #expect(forced.subtitle == "file-Film.en.forced.srt")
        #expect(forced.phase == .waitingForTV)
        #expect(Self.playlist(forced) == "index.m3u8")
        await forced.shutDown()
    }

    /// Quitting straight after Stop must still end ffmpeg and delete the session folder.
    @Test func shutDownWaitsForAStoppedVideo() async throws {
        let environment = try Self.environment()
        let controller = PlaybackController(environment: environment, showsWelcome: false, welcomeSeen: {})
        controller.play([UITestMedia.file("h264_aac.mp4")])
        await PlaybackControllerTests.eventually { controller.phase != .preparing }
        try #require(controller.phase == .waitingForTV)
        controller.stop()
        await controller.shutDown()
        #expect(Self.sessionFolders(in: environment).isEmpty)
    }

    /// Quitting straight after opening a second video over one still being prepared must clean
    /// up after both, including converted subtitles.
    @Test func shutDownWaitsForAReplacedStart() async throws {
        let environment = try Self.environment()
        let controller = PlaybackController(environment: environment, showsWelcome: false, welcomeSeen: {})
        controller.play([UITestMedia.file("h264_ac3_51.mkv")])
        await PlaybackControllerTests.eventually { !Self.sessionFolders(in: environment).isEmpty }
        try #require(!Self.sessionFolders(in: environment).isEmpty)
        controller.play([UITestMedia.file("h264_aac.mp4")])
        await controller.shutDown()
        #expect(Self.sessionFolders(in: environment).isEmpty)
    }

    private static func sessionFolders(in environment: PlaybackController.Environment) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: environment.folders.root.path)) ?? []
    }

    // MARK: - Milestone 2: sessions

    /// Inside what's converted a seek is a plain player seek; outside it, a new session starts
    /// there (spec §4.2).
    @Test func seekingOutsideTheSessionStartsANewOneThere() async throws {
        let controller = try await playingController()
        let first = try #require(controller.stream)
        await Self.playerKnowsTheEnd(controller)
        controller.seek(toMovieTime: 4)
        #expect(controller.stream === first)
        #expect(controller.loading == nil)

        controller.restart(at: 6, loading: "Moving to 0:06…")
        #expect(controller.remoteState.status == "Moving to 0:06…")
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(abs(Self.sessionStart(controller) - 6) < 0.05)
        #expect(controller.phase == .onTV)

        let second = try #require(controller.stream)
        // The new session holds some of what comes before, so going back a little is instant.
        #expect(second !== first && second.session.offset < 3)
        await PlaybackControllerTests.eventually { controller.conversionFinished }
        controller.seek(toMovieTime: 3)
        #expect(controller.loading == nil && controller.stream === second)

        controller.segments.removeAll { $0.end + second.session.offset <= 3 } // as the window does once it's far behind
        controller.seek(toMovieTime: 1)
        #expect(controller.loading != nil)
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(controller.stream !== second)
        #expect(abs(Self.sessionStart(controller) - 1) < 0.05)
        controller.seek(toMovieTime: 500) // past the end: the last second
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(controller.phase == .onTV)
        // Or up to a segment (2 s) earlier: the player may start at the beginning of the one it's in.
        #expect((7...9.6).contains(controller.movieTime))
        await controller.shutDown()
    }

    /// A session that has just started, in the middle of a film still being converted, is reported at
    /// its beginning until the TV finds its place. That isn't a TV that ran out and stopped, which
    /// is back at the beginning too: starting again for it would never end.
    @Test func aSessionStillFindingItsPlaceIsNotStartedAgain() async throws {
        let controller = try await playingController()
        controller.restart(at: 8, loading: "Moving to 0:08…")
        await PlaybackControllerTests.eventually { controller.loading == nil && controller.conversionFinished }
        await Self.playerKnowsTheEnd(controller)
        let session = try #require(controller.stream)
        try #require(session.session.startPosition > 2)
        controller.player.pause()
        controller.conversionFinished = false
        controller.hasMoved = false
        controller.heading = nil
        // A little short of all the TV knows of, but not at the video's own end.
        let end = try #require(controller.listedEnd)
        controller.movieTime = end - 1.75
        try #require(PlaybackController.hasRunOut(at: controller.movieTime, listedEnd: end, duration: controller.duration))
        controller.timeChanged(.zero)
        #expect(controller.loading == nil && controller.stream === session)

        // Once it has got going, being back there does mean it stopped.
        controller.hasMoved = true
        controller.movieTime = end - 1.75
        controller.timeChanged(.zero)
        #expect(controller.loading != nil)
        await controller.shutDown()
    }

    /// The TV reads the growing playlist again only every ten seconds or so, and a seek past what it
    /// has seen lands at the end of that: a new session starts there instead.
    @Test func aSeekPastWhatTheTVKnowsAboutTakesANewSession() async throws {
        let controller = try await playingController()
        controller.player.pause()
        controller.movieTime = 3
        #expect(controller.sessionTime(forMovieTime: 8, listedEnd: 9.9) == 8)
        #expect(controller.sessionTime(forMovieTime: 8, listedEnd: 5) == nil)
        #expect(controller.sessionTime(forMovieTime: 4, listedEnd: 5) == 4)
        // It hasn't said yet: what it has played it knows.
        #expect(controller.sessionTime(forMovieTime: 2, listedEnd: nil) == 2)
        #expect(controller.sessionTime(forMovieTime: 8, listedEnd: nil) == nil)
        await controller.shutDown()
    }

    /// Until the player has read the finished playlist, a seek further on takes a new session.
    static func playerKnowsTheEnd(_ controller: PlaybackController) async {
        await PlaybackControllerTests.eventually { (controller.listedEnd ?? 0) > 9.5 }
    }

    /// The player reports the old position until the TV has moved; skips pressed meanwhile add up.
    @Test func quickSkipsAddUp() async throws {
        let controller = try await playingController()
        await Self.playerKnowsTheEnd(controller)
        controller.player.pause()
        controller.seek(toMovieTime: 1)
        controller.skip(by: 3)
        controller.timeChanged(CMTime(seconds: 0.2, preferredTimescale: 600)) // still where it was
        #expect(controller.movieTime == 4)
        controller.skip(by: 3)
        #expect(controller.movieTime == 7)
        controller.timeChanged(CMTime(seconds: 7.1, preferredTimescale: 600)) // there
        #expect(abs(controller.movieTime - 7.1) < 0.01)
        controller.timeChanged(CMTime(seconds: 2, preferredTimescale: 600)) // moved with the TV's own remote
        #expect(controller.movieTime == 2)
        await controller.shutDown()
    }

    /// While a track change's new session starts (here waiting on the subtitles' conversion),
    /// the TV plays on: the clock keeps going, and the new session starts where playback has got
    /// to by then, not where it was when the track was chosen.
    @Test func aTrackChangeFollowsPlaybackWhileItLoads() async throws {
        // The subtitles' conversion (begun in the background when playback starts) is held until
        // the test lets it finish: a text track's new session waits on it, so until then the
        // session can't start, however fast or slow the machine.
        let mayFinish = OSAllocatedUnfairLock(initialState: false)
        let environment = try Self.environment(extractSubtitles: { pipeline, media in
            while !mayFinish.withLock({ $0 }) {
                await Self.uncancellableDelay(0.05)
            }
            return try await pipeline.extractSubtitles(media)
        })
        let controller = try await playingController(UITestMedia.file("h264_ac3_51.mkv"), environment: environment)
        await PlaybackControllerTests.eventually { controller.movieTime > 0.2 } // playing, not still buffering
        let chosenAt = controller.movieTime
        controller.selectSubtitle("track-0-2")
        // The TV plays on while the change loads. How far it gets is measured, not assumed from the
        // wall clock: a loaded CI runner plays a muted stream far slower than real time.
        var furthest = chosenAt
        await PlaybackControllerTests.eventually {
            furthest = max(furthest, controller.movieTime)
            return furthest > chosenAt + 0.4
        }
        #expect(controller.loading != nil)
        #expect(furthest > chosenAt + 0.4, "the clock keeps going")
        let watched = ContinuousClock.now // a while longer, so a quick machine proves more
        while ContinuousClock.now - watched < .seconds(1.5) {
            furthest = max(furthest, controller.movieTime)
            try await Task.sleep(for: .milliseconds(50))
        }
        mayFinish.withLock { $0 = true } // now the new session may start, from wherever playback is by then
        await PlaybackControllerTests.eventually { controller.loading == nil }
        // Copied video starts on the keyframe (every second here) before where playback was when
        // the new session began, which is no earlier than the furthest point seen before it could.
        // (A keyframe's time comes from the file's timebase, a hair short of the whole second.)
        #expect(Self.sessionStart(controller) >= furthest.rounded(.down) - 0.01)
        await controller.shutDown()
    }

    /// Free space is asked for at most every few seconds: the query takes milliseconds of the
    /// main thread, and the window is checked on every tick and segment.
    @Test func freeSpaceIsAskedForSparingly() async throws {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let environment = try Self.environment(freeSpace: {
            asked.withLock { $0 += 1 }
            return 100_000_000_000
        })
        let controller = try await playingController(environment: environment)
        let before = asked.withLock { $0 }
        for _ in 0..<5 {
            controller.manageWindow()
        }
        #expect(asked.withLock { $0 } - before <= 1)
        await controller.shutDown()
    }

    @Test func seekingBeforeTheStartGoesToTheStart() async throws {
        let controller = try await playingController()
        let first = try #require(controller.stream)
        controller.seek(toMovieTime: -20)
        #expect(controller.movieTime == 0)
        #expect(controller.stream === first) // the start is in the session: no new one
        await controller.shutDown()
    }

    /// Quitting while a seek's new session is starting leaves no ffmpeg or folder behind.
    @Test func quittingDuringASeekLeavesNothing() async throws {
        let environment = try Self.environment()
        let controller = try await playingController(environment: environment)
        controller.restart(at: 5, loading: "Moving…")
        await controller.shutDown()
        #expect(Self.sessionFolders(in: environment).isEmpty)
    }

    /// Quitting straight after several quick seeks waits for every replaced session to clean up.
    @Test func quittingDuringRapidSeeksLeavesNothing() async throws {
        let environment = try Self.environment()
        let controller = try await playingController(environment: environment)
        for target in [7.0, 2, 8, 3, 6] {
            controller.restart(at: target, loading: "Moving…")
            try await Task.sleep(for: .milliseconds(40))
        }
        await controller.shutDown()
        #expect(Self.sessionFolders(in: environment).isEmpty)
    }

    /// A replaced seek whose cleanup is slow (ffmpeg can take seconds to stop) is still waited
    /// for when quitting, not just the latest one.
    @Test func quittingWaitsForASlowCleanupOfAReplacedSeek() async throws {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let cleaning = OSAllocatedUnfairLock(initialState: 0)
        let environment = try Self.environment(startStream: { pipeline, media, request in
            let call = calls.withLock { $0 += 1; return $0 }
            do {
                return try await pipeline.start(media, at: request.start, audio: request.audio,
                                                burnIn: request.burnIn, subtitles: request.subtitles)
            } catch {
                // The replaced seek (call 2) takes a second to clean up; the last one (call 3) a moment.
                cleaning.withLock { $0 += 1 }
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + (call == 2 ? 1.0 : 0.1)) { continuation.resume() }
                }
                cleaning.withLock { $0 -= 1 }
                throw error
            }
        })
        let controller = try await playingController(environment: environment)
        controller.restart(at: 7, loading: "Moving…")
        try await Task.sleep(for: .milliseconds(20))
        controller.restart(at: 3, loading: "Moving…")
        await PlaybackControllerTests.eventually { calls.withLock { $0 } == 3 } // after settling
        await controller.shutDown()
        #expect(calls.withLock { $0 } == 3)
        #expect(cleaning.withLock { $0 } == 0)
    }

    /// While a seek's new session starts, the old one keeps playing on the TV: the window must not
    /// treat the seek's target as the playhead and delete what the TV is about to fetch.
    @Test func theWindowLeavesThePlayingSessionAloneDuringASeek() async throws {
        let controller = try await playingController()
        let folder = try #require(controller.stream?.session.folder)
        controller.conversionFinished = false
        let segments = controller.segments
        controller.restart(at: 9, loading: "Moving…")
        controller.movieTime = 400 // as if the seek's target were far ahead
        controller.manageWindow()
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("seg_00000.m4s").path))
        #expect(!segments.isEmpty && controller.segments == segments)
        await controller.shutDown()
    }

    /// A subtitle choice waiting on a slow conversion, then Stop: the abandoned choice must not
    /// leave a notice or converted files behind on the idle remote (or the next video).
    @Test func aStoppedSubtitleChoiceLeavesNoTrace() async throws {
        // Converting finishes only once the test says so, ignoring cancellation as ffmpeg's does. (A
        // fixed delay starts at play() and could be over under load before the choice is made.)
        let released = OSAllocatedUnfairLock(initialState: false)
        let environment = try Self.environment(extractSubtitles: { pipeline, _ in
            while !released.withLock({ $0 }) {
                await Self.uncancellableDelay(0.05)
            }
            return SubtitleFiles(folder: pipeline.folders.root, files: [:])
        })
        let controller = try await playingController(UITestMedia.file("h264_ac3_51.mkv"), environment: environment)
        controller.selectSubtitle("track-0-2")
        #expect(controller.loading != nil) // waiting for the conversion
        try await Task.sleep(for: .milliseconds(100))
        controller.stop()
        released.withLock { $0 = true }
        try await Task.sleep(for: .seconds(1))
        #expect(controller.notice == nil)
        #expect(controller.subtitleFiles == nil)
        await controller.shutDown()
    }

    /// The address changes while a seek's new session is starting from the old one: once it's
    /// ready, Paper Plane serves again from the new address.
    @Test func aNetworkChangeDuringASeekIsNotLost() async throws {
        let host = OSAllocatedUnfairLock<String?>(initialState: "127.0.0.1")
        let seekStarted = OSAllocatedUnfairLock(initialState: false)
        let environment = try Self.environment(host: { host.withLock { $0 } }, startStream: { pipeline, media, request in
            if request.start == 3 { // the seek: it has its address; hold it a moment
                seekStarted.withLock { $0 = true }
                await Self.uncancellableDelay(0.3)
            }
            return try await pipeline.start(media, at: request.start)
        })
        let controller = try await playingController(environment: environment)
        controller.restart(at: 3, loading: "Moving…")
        await PlaybackControllerTests.eventually { seekStarted.withLock { $0 } }
        host.withLock { $0 = "localhost" }
        controller.networkChanged()
        await PlaybackControllerTests.eventually {
            controller.loading == nil && controller.stream?.server.baseURL.host() == "localhost"
        }
        #expect(controller.stream?.server.baseURL.host() == "localhost")
        await controller.shutDown()
    }

    /// Subtitles ffmpeg can't read don't stop the video: they turn off and a notice says so.
    @Test func subtitlesThatCantBeReadTurnOffWithANotice() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pp-badsubs-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("Film.mp4")
        try FileManager.default.createSymbolicLink(at: movie, withDestinationURL: UITestMedia.file("h264_aac.mp4"))
        try Data([0xFF, 0x00, 0xFE, 0x01]).write(to: folder.appendingPathComponent("Film.en.srt"))
        let controller = try await playingController(movie)
        controller.selectSubtitle("file-Film.en.srt")
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(controller.subtitle == nil)
        #expect(controller.notice == "Paper Plane couldn't read the subtitles “English — Film.en.srt”.")
        #expect(controller.phase == .onTV)
        #expect(controller.player.rate > 0)
        await controller.shutDown()
    }

    /// Five quick skips past what's converted: each replaces the last, and only the last
    /// session survives.
    @Test func rapidSeeksLeaveOneSession() async throws {
        let environment = try Self.environment()
        let controller = try await playingController(environment: environment)
        for target in [7.0, 2, 8, 3, 6] {
            controller.restart(at: target, loading: "Moving…")
        }
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(abs(Self.sessionStart(controller) - 6) < 0.05)
        try await Task.sleep(for: .milliseconds(500))
        #expect(Self.sessionFolders(in: environment).count == 1)
        await controller.shutDown()
        #expect(Self.sessionFolders(in: environment).isEmpty)
    }

    /// Skipping on past what's converted and straight back: the session that still plays there goes
    /// on, and the one being started is dropped.
    @Test func skippingBackWhileASeekLoadsKeepsTheOldSession() async throws {
        let environment = try Self.environment()
        let controller = try await playingController(environment: environment)
        let first = try #require(controller.stream)
        controller.restart(at: 8, loading: "Moving…")
        #expect(controller.loading != nil)
        controller.seek(toMovieTime: 5)
        #expect(controller.loading == nil && controller.seekTarget == nil)
        #expect(controller.movieTime == 5)
        try await Task.sleep(for: .milliseconds(500))
        #expect(controller.stream === first && controller.phase == .onTV)
        await PlaybackControllerTests.eventually { Self.sessionFolders(in: environment).count == 1 }
        #expect(Self.sessionFolders(in: environment).count == 1)

        // Not once other tracks were chosen: the old session doesn't have them.
        controller.restart(at: nil, loading: "Switching…")
        controller.restart(at: 8, loading: "Moving…")
        controller.seek(toMovieTime: 5)
        #expect(controller.loading != nil)
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(controller.stream !== first)
        await controller.shutDown()
    }

    /// Converting the subtitles reads the whole file, which can take minutes. A video whose
    /// subtitles are on from the start doesn't wait for that: they're added once they're ready.
    @Test func aVideoDoesntWaitForItsSubtitles() async throws {
        let mayFinish = OSAllocatedUnfairLock(initialState: false)
        let environment = try Self.environment(extractSubtitles: { pipeline, media in
            while !mayFinish.withLock({ $0 }) {
                await Self.uncancellableDelay(0.05)
            }
            return try await pipeline.extractSubtitles(media)
        })
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pp-late-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("Film.mp4")
        try FileManager.default.createSymbolicLink(at: movie, withDestinationURL: UITestMedia.file("h264_aac.mp4"))
        try FileManager.default.copyItem(at: UITestMedia.file("sample.srt"),
                                         to: folder.appendingPathComponent("Film.en.forced.srt"))
        let controller = try await readyController(movie, environment: environment)
        #expect(controller.subtitle == "file-Film.en.forced.srt")
        #expect(controller.stream?.subtitleNames.isEmpty == true)
        #expect(controller.notice == nil)

        mayFinish.withLock { $0 = true }
        await PlaybackControllerTests.eventually { controller.stream?.subtitleNames.isEmpty == false }
        #expect(controller.stream?.subtitleNames["file-Film.en.forced.srt"] != nil)
        await controller.shutDown()
    }

    /// Nudged subtitles take one new session, however many clicks it took.
    @Test func subtitlesCanBeMoved() async throws {
        let started = OSAllocatedUnfairLock(initialState: [Double]())
        let environment = try Self.environment(startStream: { pipeline, media, request in
            started.withLock { $0.append(request.subtitleDelay) }
            return try await pipeline.start(media, at: request.start, audio: request.audio, burnIn: request.burnIn,
                                            subtitles: request.subtitles, subtitleDelay: request.subtitleDelay)
        })
        let controller = try await playingController(UITestMedia.file("h264_ac3_51.mkv"), environment: environment)
        controller.moveSubtitles(by: 1) // off: nothing to move
        #expect(controller.subtitleDelay == 0 && controller.remoteState.subtitleDelay == nil)
        controller.selectSubtitle("track-0-2")
        await PlaybackControllerTests.eventually { controller.subtitlesAreRead && controller.loading == nil }
        #expect(controller.remoteState.subtitleDelay == 0)
        let before = started.withLock { $0.count }

        for _ in 0..<3 {
            controller.moveSubtitles(by: 0.25)
        }
        #expect(controller.remoteState.subtitleDelay == 0.75)
        await PlaybackControllerTests.eventually { controller.stream?.subtitleDelay == 0.75 }
        #expect(started.withLock { Array($0.dropFirst(before)) } == [0.75])
        let folder = try #require(controller.stream?.session.folder)
        let vtt = try String(contentsOf: folder.appendingPathComponent("sub_0.vtt"), encoding: .utf8)
        #expect(vtt.contains("00:00:01.75"), "one second in, and three quarters later")
        controller.setSubtitleDelay(-500)
        #expect(controller.subtitleDelay == -60)
        await controller.shutDown()
    }

    /// Subtitles moved while a seek loads get their session even if that seek is given up on.
    @Test func subtitlesMovedDuringAnAbandonedSeekStillMove() async throws {
        let holdsSeeks = OSAllocatedUnfairLock(initialState: false)
        let environment = try Self.environment(startStream: { pipeline, media, request in
            if holdsSeeks.withLock({ $0 }) {
                try await Task.sleep(for: .seconds(60)) // until it's cancelled
            }
            return try await pipeline.start(media, at: request.start, audio: request.audio, burnIn: request.burnIn,
                                            subtitles: request.subtitles, subtitleDelay: request.subtitleDelay)
        })
        let controller = try await playingController(UITestMedia.file("h264_ac3_51.mkv"), environment: environment)
        controller.selectSubtitle("track-0-2")
        await PlaybackControllerTests.eventually {
            controller.subtitlesAreRead && controller.loading == nil && controller.conversionFinished
        }
        holdsSeeks.withLock { $0 = true }
        controller.restart(at: 8, loading: "Moving…")
        controller.moveSubtitles(by: 0.5)
        await controller.movingSubtitles?.value // which leaves it to the seek's session
        #expect(controller.seekTarget == 8 && controller.stream?.subtitleDelay == 0)

        holdsSeeks.withLock { $0 = false }
        controller.seek(toMovieTime: 5)
        await PlaybackControllerTests.eventually { controller.stream?.subtitleDelay == 0.5 }
        #expect(controller.stream?.subtitleDelay == 0.5)
        await controller.shutDown()
    }

    /// Between 1 and 2 GB free the window already keeps less ahead, so the user hears why then.
    @Test func theLowSpaceNoticeComesWithTheSmallerWindow() async throws {
        let controller = try await playingController(environment: try Self.environment(freeSpace: { 1_500_000_000 }))
        controller.manageWindow()
        #expect(controller.notice == "Your Mac is low on disk space, so Paper Plane converts only a few minutes ahead.")
        await controller.shutDown()
    }

    @Test func somethingUnexpectedSaysWhatToDoWithoutTheErrorText() {
        struct Odd: Error {}
        #expect(PlaybackError.message(for: Odd()) == "Something went wrong. Try again, or choose another video.")
    }

    @Test func switchingAudioStartsANewSessionWithIt() async throws {
        let controller = try await playingController(UITestMedia.file("h264_multiaudio.mkv"))
        let state = controller.remoteState
        #expect(state.audioChoices.map(\.name) == ["English (Stereo)", "Japanese (5.1)"])
        #expect(state.audio == state.audioChoices[1].id) // the file's default
        controller.selectAudio(state.audioChoices[0].id)
        #expect(controller.remoteState.status == "Switching to English (Stereo)…")
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(controller.stream?.plan.audio == controller.audioTracks[0].ref)
        #expect(controller.remoteState.audio == state.audioChoices[0].id)
        await controller.shutDown()
    }

    @Test func textSubtitlesSwitchOnAndOff() async throws {
        let controller = try await playingController(UITestMedia.file("h264_ac3_51.mkv"))
        #expect(controller.remoteState.subtitleChoices.map(\.name) == ["Subtitles"])
        #expect(controller.subtitle == nil) // off unless forced
        controller.selectSubtitle("track-0-2")
        await PlaybackControllerTests.eventually { controller.loading == nil }
        await PlaybackControllerTests.eventually { await Self.selectedSubtitleTitle(controller) == "Subtitles" }
        #expect(await Self.selectedSubtitleTitle(controller) == "Subtitles")

        controller.selectSubtitle(nil)
        await PlaybackControllerTests.eventually { await Self.selectedSubtitleTitle(controller) == nil }
        #expect(await Self.selectedSubtitleTitle(controller) == nil)
        #expect(controller.subtitle == nil)
        await controller.shutDown()
    }

    /// A sidecar marked forced is on from the start (spec §4, step 2).
    @Test func forcedSubtitlesAreOnFromTheStart() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pp-forced-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("Film.mp4")
        try FileManager.default.createSymbolicLink(at: movie, withDestinationURL: UITestMedia.file("h264_aac.mp4"))
        try FileManager.default.copyItem(at: UITestMedia.file("sample.srt"),
                                         to: folder.appendingPathComponent("Film.en.forced.srt"))
        let controller = try await readyController(movie)
        #expect(controller.subtitle == "file-Film.en.forced.srt")
        await PlaybackControllerTests.eventually { await Self.selectedSubtitleTitle(controller) != nil }
        #expect(await Self.selectedSubtitleTitle(controller) == "English — Film.en.forced.srt (Forced)")
        await controller.shutDown()
    }

    @Test(.enabled("Needs an ffmpeg built with libass, like the bundled one") {
        await UITestMedia.ffmpegHasFilter("subtitles")
    })
    func alwaysBurnInDrawsTextSubtitlesIntoThePicture() async throws {
        let environment = try Self.environment(settings: PlaybackSettings(alwaysBurnInSubtitles: true))
        let controller = try await playingController(UITestMedia.file("h264_ac3_51.mkv"), environment: environment)
        controller.selectSubtitle("track-0-2")
        #expect(controller.remoteState.status == "Adding subtitles…")
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(controller.stream?.plan.burnIn == .text)
        controller.selectSubtitle(nil)
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(controller.stream?.plan.burnIn == nil)
        await controller.shutDown()
    }

    /// A film can reach its end before a track change, or while one loads. There's nothing to
    /// convert from there on, and no subtitles left, so the new session starts a moment before.
    @Test(.enabled("Needs an ffmpeg built with libass, like the bundled one") {
        await UITestMedia.ffmpegHasFilter("subtitles")
    })
    func tracksCanBeChangedAtTheEnd() async throws {
        let environment = try Self.environment(settings: PlaybackSettings(alwaysBurnInSubtitles: true))
        let controller = try await playingController(UITestMedia.file("h264_ac3_51.mkv"), environment: environment)
        controller.togglePause()
        let duration = try #require(controller.duration)
        controller.movieTime = duration
        controller.selectSubtitle("track-0-2")
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(controller.phase == .onTV)
        #expect(controller.stream?.plan.burnIn == .text)
        #expect(abs(Self.sessionStart(controller) - (duration - 1)) < 0.05)
        await controller.shutDown()
    }

    /// When the Mac's address changes, the TV can't reach the old one: serve again from the new
    /// address at the current time (spec §6).
    @Test func aNewNetworkAddressServesTheVideoAgain() async throws {
        let host = OSAllocatedUnfairLock<String?>(initialState: "127.0.0.1")
        let controller = try await playingController(environment: try Self.environment(host: { host.withLock { $0 } }))
        let first = try #require(controller.stream)
        controller.networkChanged() // same address: nothing to do
        #expect(controller.loading == nil) // a new session would have started loading
        #expect(controller.stream === first)
        host.withLock { $0 = nil }
        controller.networkChanged() // offline for now: carry on, and serve again once back
        #expect(controller.loading == nil)
        #expect(controller.stream === first)

        host.withLock { $0 = "localhost" }
        controller.networkChanged()
        #expect(controller.remoteState.status == "Reconnecting…")
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(controller.stream?.server.baseURL.host() == "localhost")
        await controller.shutDown()
    }

    /// The converted-video window applied to a real session (its numbers are SegmentWindow's
    /// tests): with little disk space ffmpeg rests once 5 minutes ahead and the user is told
    /// once; what the player has left more than 5 minutes behind is deleted, and seeking back
    /// there starts a new session (spec §4.2, §6). A test clip converts in a blink, so the
    /// conversion's progress is set by hand.
    @Test func theWindowRestsFFmpegAndDeletesWhatIsBehind() async throws {
        let controller = try await playingController(environment: try Self.environment(freeSpace: { 900_000_000 }))
        let folder = try #require(controller.stream?.session.folder)
        try #require(controller.segments.count >= 2) // seg_00000 and seg_00001 are there to delete
        controller.togglePause()
        controller.conversionFinished = false
        controller.segments = (0..<61).map { SegmentWindow.Segment(index: $0, start: Double($0) * 6, end: Double($0 + 1) * 6) }
        controller.convertedEnd = 366

        controller.manageWindow()
        #expect(controller.conversionPaused) // 366 s ahead of 0: past 5 minutes
        #expect(controller.notice == "Your Mac is low on disk space, so Paper Plane converts only a few minutes ahead.")

        controller.movieTime = 360
        controller.manageWindow()
        #expect(!controller.conversionPaused) // 6 s ahead: converting again
        #expect(controller.segments.first?.index == 9) // 0–8 ended more than 300 s before 360
        #expect(controller.remoteState.convertedFrom == 54) // the scrubber doesn't show deleted parts as ready
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("seg_00000.m4s").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("seg_00001.m4s").path))

        controller.dismissNotice()
        controller.manageWindow()
        #expect(controller.notice == nil) // said once

        controller.seek(toMovieTime: 1) // deleted: a new session
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(abs(Self.sessionStart(controller) - 1) < 0.05)
        await controller.shutDown()
    }

    /// Where in the movie the current session starts playing.
    private static func sessionStart(_ controller: PlaybackController) -> Double {
        controller.stream.map { $0.session.offset + $0.session.startPosition } ?? 0
    }

    /// The title of the subtitle option the player shows, or nil.
    private static func selectedSubtitleTitle(_ controller: PlaybackController) async -> String? {
        guard let item = controller.player.currentItem,
              let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
              let option = item.currentMediaSelection.selectedMediaOption(in: group)
        else { return nil }
        let titles = AVMetadataItem.metadataItems(from: option.commonMetadata, filteredByIdentifier: .commonIdentifierTitle)
        return try? await titles.first?.load(.stringValue)
    }
}

enum UITestMedia {
    /// core/Tests/PaperPlaneUITests/PlaybackControllerTests.swift → the repository root.
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func file(_ name: String) -> URL {
        repoRoot.appendingPathComponent("testdata/media/\(name)")
    }

    static var available: Bool {
        ToolPaths.locate() != nil && FileManager.default.fileExists(atPath: file("h264_aac.mp4").path)
    }

    /// Whether the ffmpeg under test has a filter, e.g. `subtitles` (libass).
    static func ffmpegHasFilter(_ name: String) async -> Bool {
        await ffmpegListing("-filters", has: name)
    }

    /// Whether the ffmpeg under test has a demuxer, e.g. `dash` (which needs libxml2: Homebrew's
    /// ffmpeg hasn't it, the bundled one has).
    static func ffmpegHasDemuxer(_ name: String) async -> Bool {
        await ffmpegListing("-demuxers", has: name)
    }

    /// Whether ffmpeg's `listing` (`-filters`, `-demuxers`) has a line for `name`: its second word.
    private static func ffmpegListing(_ listing: String, has name: String) async -> Bool {
        guard let tools = ToolPaths.locate() else { return false }
        let process = Process()
        process.executableURL = tools.ffmpeg
        process.arguments = ["-hide_banner", listing]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return output.split(separator: "\n").contains { $0.split(separator: " ").dropFirst().first == Substring(name) }
    }
}
