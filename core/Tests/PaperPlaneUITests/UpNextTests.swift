import AVFoundation
import Foundation
import os
@testable import PaperPlaneCore
import Testing
@testable import PaperPlaneUI

/// The queue's own rules, with nothing converted.
@MainActor
struct UpNextTests {
    static func file(_ name: String) -> URL { URL(fileURLWithPath: "/Movies/\(name)") }

    private func controller() -> PlaybackController {
        PlaybackController(environment: PlaybackControllerTests.environment(probe: PlaybackControllerTests.preparesForever),
                           showsWelcome: false, welcomeSeen: {})
    }

    @Test func severalVideosPlayInOrder() async {
        let controller = controller()
        controller.play([Self.file("Show 10.mkv"), Self.file("Show 2.mkv"), Self.file("notes.txt"), Self.file("Show 1.mkv")])
        #expect(controller.title == "Show 1")
        #expect(controller.upNext.map(\.title) == ["Show 2", "Show 10"]) // as Finder sorts them
        #expect(controller.remoteState.upNext.map(\.title) == ["Show 2", "Show 10"])

        // Another video now comes before what's already waiting, which stays.
        controller.play([Self.file("Film.mkv")])
        #expect(controller.title == "Film")
        #expect(controller.upNext.map(\.title) == ["Show 2", "Show 10"])
        controller.playNext()
        #expect(controller.title == "Show 2")
        #expect(controller.upNext.map(\.title) == ["Show 10"])
        controller.stop()
        #expect(controller.upNext.map(\.title) == ["Show 10"])
        await controller.shutDown()
    }

    @Test func videosCanWaitForTheOneThatsOpen() async {
        let controller = controller()
        controller.addToUpNext([Self.file("A.mkv")]) // nothing open: it plays
        #expect(controller.title == "A" && controller.upNext.isEmpty)
        controller.addToUpNext([Self.file("B.mkv")])
        #expect(controller.title == "A" && controller.notice == "“B” plays next.")
        controller.addToUpNext([URL(string: "https://www.example.com/watch")!])
        #expect(controller.upNext.map(\.title) == ["B", "example.com"])
        controller.addToUpNext([Self.file("C.mkv"), Self.file("D.mkv")])
        #expect(controller.notice == "2 videos added to Up Next.")
        controller.addToUpNext([Self.file("notes.txt")])
        #expect(controller.upNext.count == 4 && controller.title == "A")
        #expect(controller.notice == "“notes.txt” isn't a video file.")

        let ids = controller.upNext.map(\.id)
        controller.moveInUpNext(ids[2], by: -1)
        controller.moveInUpNext(ids[0], by: -1) // already first
        #expect(controller.upNext.map(\.title) == ["B", "C", "example.com", "D"])
        controller.removeFromUpNext(ids[0])
        controller.playFromUpNext(ids[3])
        #expect(controller.title == "D")
        #expect(controller.upNext.map(\.title) == ["C", "example.com"])
        await controller.shutDown()
    }

    /// The next episode shows only while nothing is queued, and can be turned down.
    @Test func theNextEpisodeFollowsUnlessSomethingIsQueued() async {
        let controller = controller()
        controller.play([Self.file("Show S01E01.mkv")])
        let episode = QueueItem(.file(Self.file("Show S01E02.mkv")))
        controller.nextEpisode = episode
        #expect(controller.next == episode)
        #expect(controller.remoteState.upNext == [.init(id: episode.id, title: "Show S01E02", isNextEpisode: true)])
        controller.addToUpNext([Self.file("Film.mkv")])
        #expect(controller.next?.title == "Film")
        #expect(controller.remoteState.upNext.map(\.isNextEpisode) == [false])
        controller.removeFromUpNext(controller.upNext[0].id)
        #expect(controller.next == episode)
        controller.removeFromUpNext(episode.id)
        #expect(controller.next == nil)
        await controller.shutDown()
    }

    /// An episode keeps the languages chosen for the one before, unless it has choices of its own.
    @Test func anEpisodeKeepsTheLanguages() {
        func audio(_ index: Int, _ language: String, title: String? = nil) -> AudioTrack {
            AudioTrack(ref: TrackRef(index: index), codec: .aac, channels: 2, language: language, title: title, isDefault: index == 1)
        }
        func subtitles(_ index: Int, _ language: String, forced: Bool = false) -> SubtitleOption {
            SubtitleOption(source: .embedded(TrackRef(index: index)), language: language, title: nil, isForced: forced, isText: true)
        }
        let media = PlaybackMedia(
            input: .file(Self.file("Show S01E02.mkv")),
            info: MediaInfo(duration: 3_000, video: [], audio: [audio(1, "eng"), audio(2, "jpn"), audio(3, "jpn", title: "Commentary")],
                            subtitles: []),
            subtitles: [subtitles(4, "eng", forced: true), subtitles(5, "eng"), subtitles(6, "fre")])

        let plain = PlaybackController.opening(media, startAt: nil, entry: nil, preference: nil)
        #expect(plain == Opening(subtitle: "track-0-4")) // the forced ones

        let japanese = TrackPreference(audioLanguage: "jpn", subtitles: subtitles(9, "eng"))
        let kept = PlaybackController.opening(media, startAt: nil, entry: nil, preference: japanese)
        #expect(kept.audio == TrackRef(index: 2) && kept.subtitle == "track-0-5")

        let missing = TrackPreference(audioLanguage: "ger", subtitles: subtitles(9, "ger"))
        #expect(PlaybackController.opening(media, startAt: nil, entry: nil, preference: missing) == plain)

        var entry = WatchHistory.Entry(source: .file(Self.file("Show S01E02.mkv")), title: "", position: 1_000, duration: 3_000,
                                       audio: "track-0-3", subtitle: nil, subtitleDelay: 2)
        let resumed = PlaybackController.opening(media, startAt: nil, entry: entry, preference: japanese)
        #expect(resumed == Opening(start: 1_000, isResumed: true, audio: TrackRef(index: 3), subtitle: nil, subtitleDelay: 2))
        // A link that names a time wins over where it was left.
        #expect(PlaybackController.opening(media, startAt: 30, entry: entry, preference: nil).start == 30)
        entry.subtitle = "track-0-99" // no longer there
        #expect(PlaybackController.opening(media, startAt: nil, entry: entry, preference: nil).subtitle == "track-0-4")
    }
}

/// One video after another, and going on where one was left, with real conversions.
@MainActor
@Suite(.enabled(if: UITestMedia.available, "Needs ffmpeg (brew install ffmpeg) and scripts/make-test-media.sh"), .takesTurns)
struct UpNextMediaTests {
    /// A folder of episodes, each the ten-second clip.
    private func episodes(_ count: Int, clip: String = "h264_aac.mp4") throws -> (folder: URL, files: [URL]) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pp-episodes-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (1...count).map { folder.appendingPathComponent("Show S01E0\($0).\((clip as NSString).pathExtension)") }
        for file in files {
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: UITestMedia.file(clip))
        }
        return (folder, files)
    }

    private func onTV(_ controller: PlaybackController) async throws {
        controller.player.isMuted = true
        await PlaybackControllerTests.eventually { controller.phase == .waitingForTV }
        controller.externalPlaybackChanged(active: true)
        await PlaybackControllerTests.eventually { controller.conversionFinished && !controller.isPaused }
        try #require(controller.phase == .onTV && controller.conversionFinished)
    }

    /// A TV that has played a video right out closes its AirPlay session, and takes nothing more for
    /// a while: the video is held just before its end instead, and can be played again from there.
    @Test func aVideoIsHeldJustBeforeItsEnd() async throws {
        let (folder, files) = try episodes(1)
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = PlaybackController(environment: try PlaybackControllerMediaTests.environment(),
                                            showsWelcome: false, welcomeSeen: {})
        controller.play([files[0]])
        try await onTV(controller)
        await PlaybackControllerMediaTests.playerKnowsTheEnd(controller)
        let item = try #require(controller.player.currentItem)
        let playedOut = OSAllocatedUnfairLock(initialState: false)
        let observer = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { _ in playedOut.withLock { $0 = true } }
        defer { NotificationCenter.default.removeObserver(observer) }

        controller.seek(toMovieTime: 9)
        await PlaybackControllerTests.eventually { controller.hasEnded }
        #expect(controller.hasEnded)
        try await Task.sleep(for: .seconds(1))
        #expect(!playedOut.withLock { $0 })
        #expect(controller.player.rate == 0 && controller.player.currentItem === item)
        #expect(controller.history.entry(for: .file(files[0]))?.isFinished == true)

        controller.togglePause() // again, from the start
        #expect(!controller.hasEnded)
        await PlaybackControllerTests.eventually { controller.player.rate > 0 && controller.movieTime < 5 }
        #expect(controller.player.rate > 0 && controller.movieTime < 5)
        await controller.shutDown()
    }

    /// A TV stops when it has played all it knows of, which isn't always the end of the video.
    @Test func knowsAStopForWantOfVideoFromTheEnd() {
        #expect(PlaybackController.hasRunOut(at: 11, listedEnd: 12, duration: 600))
        #expect(PlaybackController.hasRunOut(at: 11, listedEnd: 12, duration: nil)) // live
        #expect(!PlaybackController.hasRunOut(at: 11, listedEnd: 60, duration: 600)) // stopped for something else
        #expect(!PlaybackController.hasRunOut(at: 599, listedEnd: 600, duration: 600))
        #expect(!PlaybackController.hasRunOut(at: 11, listedEnd: nil, duration: 600))
    }

    @Test func theNextEpisodeIsReadyBeforeThisOneEnds() async throws {
        let (folder, files) = try episodes(2)
        defer { try? FileManager.default.removeItem(at: folder) }
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let environment = try PlaybackControllerMediaTests.environment(startStream: { pipeline, media, request in
            starts.withLock { $0 += 1 }
            return try await pipeline.start(media, at: request.start, audio: request.audio, burnIn: request.burnIn,
                                            subtitles: request.subtitles)
        })
        let controller = PlaybackController(environment: environment, showsWelcome: false, welcomeSeen: {})
        controller.play([files[0]])
        try await onTV(controller)
        await PlaybackControllerTests.eventually { controller.prepared != nil }
        let prepared = try #require(controller.prepared)
        #expect(prepared.item.title == "Show S01E02")
        let ready = try #require(await prepared.ready?.value)
        let item = try #require(controller.player.currentItem)

        // The real end, played to.
        await PlaybackControllerMediaTests.playerKnowsTheEnd(controller)
        controller.seek(toMovieTime: 9.5)
        await PlaybackControllerTests.eventually { controller.title == "Show S01E02" && controller.phase == .waitingForTV }
        #expect(controller.title == "Show S01E02")
        #expect(controller.stream === ready.stream) // nothing started again
        #expect(starts.withLock { $0 } == 2)
        #expect(controller.player.currentItem != nil && controller.player.currentItem !== item)
        #expect(controller.history.entry(for: .file(files[0]))?.isFinished == true)

        // It's converted to its end now that it's its turn, and nothing follows it.
        controller.externalPlaybackChanged(active: true)
        await PlaybackControllerTests.eventually { controller.conversionFinished }
        #expect(controller.conversionFinished)
        #expect(controller.next == nil)
        controller.reachedEnd()
        #expect(controller.phase == .onTV && controller.title == "Show S01E02")
        await controller.shutDown()
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: environment.folders.root.path)) ?? []).isEmpty)
    }

    /// Something else was queued, or everything stopped: what was got ready leaves nothing behind.
    @Test func whatWasGotReadyIsDiscardedWhenPlansChange() async throws {
        let (folder, files) = try episodes(2)
        defer { try? FileManager.default.removeItem(at: folder) }
        let environment = try PlaybackControllerMediaTests.environment()
        let controller = PlaybackController(environment: environment, showsWelcome: false, welcomeSeen: {})
        controller.play([files[0]])
        try await onTV(controller)
        await PlaybackControllerTests.eventually { controller.prepared != nil }
        controller.addToUpNext([UITestMedia.file("h264_multiaudio.mkv")])
        #expect(controller.prepared?.item.title == "h264_multiaudio")
        controller.stop()
        #expect(controller.prepared == nil)
        await controller.shutDown()
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: environment.folders.root.path)) ?? []).isEmpty)
    }

    @Test func settingsTurnBothOff() async throws {
        let (folder, files) = try episodes(2)
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = PlaybackController(
            environment: try PlaybackControllerMediaTests.environment(
                settings: PlaybackSettings(playsNextEpisode: false, remembersPlayback: false)),
            showsWelcome: false, welcomeSeen: {})
        controller.play([files[0]])
        try await onTV(controller)
        try await Task.sleep(for: .milliseconds(300))
        #expect(controller.next == nil)
        controller.stop()
        #expect(controller.history.entries.isEmpty)
        await controller.shutDown()
    }

    /// A film left part-way goes on from there, with its tracks, and can start over.
    @Test func goesOnFromWhereItWasLeft() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pp-resume-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let film = folder.appendingPathComponent("Film.mkv") // 160 seconds
        let made = try await ProcessRunner.run(try #require(ToolPaths.locate()).ffmpeg, arguments: [
            "-v", "error", "-stream_loop", "15", "-i", UITestMedia.file("h264_multiaudio.mkv").path, "-map", "0:v", "-map", "0:a",
            "-c", "copy", film.path,
        ])
        try #require(made.status == 0)
        let controller = PlaybackController(environment: try PlaybackControllerMediaTests.environment(), showsWelcome: false,
                                            welcomeSeen: {})
        controller.play([film])
        try await onTV(controller)
        #expect(!controller.offersStartOver)
        let french = try #require(controller.audioTracks.last?.ref)
        controller.selectAudio(french.id)
        await PlaybackControllerTests.eventually { controller.loading == nil && controller.conversionFinished }
        controller.seek(toMovieTime: 70)
        controller.stop()

        let entry = try #require(controller.history.entries.first)
        #expect(entry.title == "Film" && abs(entry.position - 70) < 1 && entry.audio == french.id)
        #expect(controller.remoteState.recents.map(\.note) == ["2 min left"])

        controller.playRecent(entry.id)
        await PlaybackControllerTests.eventually { controller.phase == .waitingForTV }
        #expect(abs(controller.movieTime - entry.position) < 0.1)
        #expect(controller.audio == french)
        #expect(controller.notice == "Resumed from 1:10." && controller.remoteState.offersStartOver)

        controller.startOver()
        #expect(controller.notice == nil)
        await PlaybackControllerTests.eventually { controller.loading == nil }
        #expect(controller.movieTime < 1 && controller.phase == .waitingForTV)
        await controller.shutDown()
    }
}
