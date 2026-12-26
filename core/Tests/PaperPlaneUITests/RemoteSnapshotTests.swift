import AppKit
import SwiftUI
import Testing
@testable import PaperPlaneUI

/// Renders every state of the remote, light and dark, with SwiftUI's ImageRenderer: no window,
/// no screen recording. `scripts/render-ui.sh` writes them to docs/design/ for review; otherwise
/// they go to a temporary folder and the test checks that each one rendered.
@MainActor
struct RemoteSnapshotTests {
    static let states: [(String, RemoteState)] = {
        let movie = RemoteState(phase: .playing, title: "The Grand Budapest Hotel", detail: "1080p · 1 h 39 min",
                                elapsed: 1_234, duration: 5_940, converted: 2_100, volume: 0.7)
        var paused = movie
        paused.phase = .paused
        var preparing = movie
        preparing.phase = .preparing
        preparing.elapsed = 0
        preparing.converted = nil
        var choosing = movie
        choosing.phase = .choosingTV(tvWentAway: false)
        choosing.elapsed = 0
        choosing.converted = 12
        var lost = movie
        lost.phase = .choosingTV(tvWentAway: true)
        var hdr = movie
        hdr.title = "Planet Earth II — Islands (a very long title that has to wrap onto two lines)"
        hdr.detail = "4K · HDR10 · 58 min"
        var failed = movie
        failed.phase = .failed("Paper Plane couldn't read this file. It may be damaged or not a video.")
        var notice = movie
        notice.notice = "“Holiday photos.zip” isn't a video file."
        var tracks = movie
        tracks.audioChoices = [.init(id: "a1", name: "English (5.1)"), .init(id: "a2", name: "French (Stereo)")]
        tracks.audio = "a1"
        tracks.subtitleChoices = [.init(id: "s1", name: "English"), .init(id: "s2", name: "English — SDH")]
        tracks.subtitle = "s1"
        var moving = tracks
        moving.loading = "Moving to 1:12:40…"
        var failedWithLog = failed
        failedWithLog.phase = .failed("Paper Plane couldn't convert this video. Try another file.")
        failedWithLog.canShowLog = true
        var choosingAgain = choosing
        choosingAgain.showsTVHelp = false
        var live = movie
        live.title = "Evening news"
        live.detail = "1080p"
        live.duration = nil
        live.converted = nil
        live.isLive = true
        let recents = [
            RemoteState.Recent(id: "1", title: "The Grand Budapest Hotel", fraction: 0.35, note: "1 h 5 min left"),
            RemoteState.Recent(id: "2", title: "Severance S02E04 Woe’s Hollow 1080p WEB-DL", fraction: 1, note: "Watched"),
            RemoteState.Recent(id: "3", title: "Big Buck Bunny", fraction: 0.8, note: "2 min left"),
        ]
        var queue = movie
        queue.upNext = [.init(title: "Moonrise Kingdom"), .init(title: "The French Dispatch"), .init(title: "youtube.com")]
        var episode = movie
        episode.title = "Severance S02E04"
        episode.upNext = [.init(title: "Severance S02E05", isNextEpisode: true)]
        var resumed = movie
        resumed.notice = "Resumed from 20:34."
        resumed.offersStartOver = true
        return [
            ("recents", RemoteState(recents: recents)),
            ("up-next", queue),
            ("next-episode", episode),
            ("resumed", resumed),
            ("welcome", RemoteState(showsWelcome: true)),
            ("idle", RemoteState()),
            ("preparing", preparing),
            ("choosing-tv", choosing),
            ("playing", movie),
            ("paused", paused),
            ("tv-went-away", lost),
            ("long-title-hdr", hdr),
            ("failed", failed),
            ("notice", notice),
            ("tracks", tracks),
            ("moving", moving),
            ("failed-with-log", failedWithLog),
            ("choosing-tv-again", choosingAgain),
            ("live", live),
        ]
    }()

    /// In the menu bar panel the popover draws the background, pointer included, so the remote
    /// leaves its own off; anywhere else it keeps a solid one.
    @Test func theRemoteCanLeaveTheBackgroundToItsContainer() throws {
        // Drawn through AppKit, as the panel shows it: ImageRenderer paints a placeholder under
        // views it can't draw (the drop target), which only a solid background hides.
        func cornerAlpha(drawsBackground: Bool) throws -> CGFloat {
            let view = NSHostingView(rootView: RemoteView(state: RemoteState(), actions: RemoteActions(),
                                                          drawsBackground: drawsBackground) {
                Image(systemName: "airplayvideo")
            })
            view.frame.size = view.fittingSize
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return try #require(bitmap.colorAt(x: 1, y: 1)).alphaComponent
        }
        #expect(try cornerAlpha(drawsBackground: true) == 1)
        #expect(try cornerAlpha(drawsBackground: false) == 0)
    }

    @Test func rendersEveryStateInLightAndDark() throws {
        let folder = ProcessInfo.processInfo.environment["PAPERPLANE_SNAPSHOT_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("paperplane-snapshots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, state) in Self.states {
            for scheme in [ColorScheme.light, .dark] {
                let artwork = state.phase == .preparing || name == "failed" ? nil : Self.sampleArtwork
                let view = RemoteView(state: state, artwork: artwork, actions: RemoteActions()) {
                    // Stand-in for AVRoutePickerView, which ImageRenderer can't draw; the app sets
                    // the real one's colour to match (RoutePicker.swift).
                    Image(systemName: "airplayvideo").font(.system(size: 17)).foregroundStyle(.primary)
                }
                .environment(\.colorScheme, scheme)
                .environment(\.drawsMenusAsLabels, true)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let image = try #require(renderer.cgImage, "\(name) didn't render")
                #expect(image.width == Int(RemoteView<Image>.width * 2), "\(name)")
                #expect(image.height > 200, "\(name)")
                let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try png.write(to: folder.appendingPathComponent("remote-\(name)-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
    }

    /// What shows only for a moment: videos dragged over the window, and the subtitles' timing.
    @Test func rendersWhatOnlyShowsForAMoment() throws {
        let folder = ProcessInfo.processInfo.environment["PAPERPLANE_SNAPSHOT_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("paperplane-snapshots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for scheme in [ColorScheme.light, .dark] {
            let views: [(String, AnyView)] = [
                ("drop-now", AnyView(DropChoice(place: .now).frame(width: 420, height: 320))),
                ("drop-up-next", AnyView(DropChoice(place: .upNext).frame(width: 420, height: 320))),
            ]
            for (name, view) in views {
                let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme))
                renderer.scale = 2
                let image = try #require(renderer.cgImage, "\(name) didn't render")
                #expect(image.width == 840)
                let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try png.write(to: folder.appendingPathComponent("remote-\(name)-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
        // These have a scroll view and small AppKit buttons, which AppKit has to draw.
        var longQueue = RemoteState(phase: .playing, title: "Severance S02E01", duration: 3_000)
        longQueue.upNext = (2...9).map { .init(title: "Severance S02E0\($0)") }
        let drawn: [(String, AnyView)] = [
            ("subtitle-timing", AnyView(SubtitleTiming(delay: 1.5, set: { _ in }, done: {}).frame(width: 380).padding(20))),
            ("up-next-long", AnyView(UpNextList(state: longQueue, actions: RemoteActions()).frame(width: 420))),
        ]
        for (name, view) in drawn {
            let host = NSHostingView(rootView: view.background(.background))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            #expect(bitmap.pixelsWide >= 420)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: folder.appendingPathComponent("remote-\(name).png"))
        }
    }

    /// Dropped files and links arrive in the order they were dragged.
    @Test func readsWhatWasDropped() async {
        let urls = [URL(fileURLWithPath: "/Movies/B é.mkv"), URL(fileURLWithPath: "/Movies/A.mkv"), URL(string: "https://example.com/v")!]
        let dropped = await VideoDrop.urls(from: urls.map { NSItemProvider(object: $0 as NSURL) })
        #expect(dropped == urls)
    }

    /// Settings is all AppKit-backed switches, which ImageRenderer can't draw, so AppKit draws
    /// it offscreen instead (still no window on screen, no screen recording).
    @Test func rendersSettingsInLightAndDark() throws {
        let folder = ProcessInfo.processInfo.environment["PAPERPLANE_SNAPSHOT_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("paperplane-snapshots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = try #require(UserDefaults(suiteName: "dev.paperplane.snapshots.\(UUID().uuidString)"))
        let store = SettingsStore(defaults: defaults)
        store.allowSurround = true
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let view = NSHostingView(rootView: SettingsView(store: store))
            view.appearance = NSAppearance(named: appearance)
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            #expect(bitmap.pixelsWide > 400, "\(name)")
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("settings-\(name).png"))
        }
    }

    /// A stand-in video frame: a sky, a sun and hills.
    static let sampleArtwork: Image = {
        let size = CGSize(width: 640, height: 360)
        let image = NSImage(size: size, flipped: false) { rect in
            let sky = NSGradient(starting: NSColor(calibratedRed: 0.98, green: 0.62, blue: 0.40, alpha: 1),
                                 ending: NSColor(calibratedRed: 0.36, green: 0.30, blue: 0.62, alpha: 1))
            sky?.draw(in: rect, angle: 90)
            NSColor(calibratedRed: 1, green: 0.86, blue: 0.55, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 380, y: 150, width: 90, height: 90)).fill()
            for (index, color) in [(0, NSColor(calibratedRed: 0.20, green: 0.24, blue: 0.40, alpha: 1)),
                                   (1, NSColor(calibratedRed: 0.12, green: 0.15, blue: 0.28, alpha: 1))] {
                let hills = NSBezierPath()
                hills.move(to: .zero)
                hills.curve(to: NSPoint(x: 640, y: CGFloat(80 - index * 30)),
                            controlPoint1: NSPoint(x: 220, y: CGFloat(200 - index * 60)),
                            controlPoint2: NSPoint(x: 420, y: CGFloat(20 + index * 10)))
                hills.line(to: NSPoint(x: 640, y: 0))
                hills.close()
                color.setFill()
                hills.fill()
            }
            return true
        }
        return Image(nsImage: image)
    }()
}
