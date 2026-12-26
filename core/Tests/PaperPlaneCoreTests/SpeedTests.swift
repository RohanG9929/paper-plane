import AVFoundation
import Foundation
import Testing
@testable import PaperPlaneCore

/// What scripts/measure-speed.sh passes on.
private enum SpeedSetup {
    static let folder = ProcessInfo.processInfo.environment["PAPERPLANE_SPEED_MEDIA"].map { URL(fileURLWithPath: $0) }
    static let site = ProcessInfo.processInfo.environment["PAPERPLANE_SPEED_SITE"].flatMap { URL(string: $0) }
    static let rounds = 3
}

/// How long the waits a viewer notices take: opening a video, jumping in it, and pressing back just
/// after a jump. Not a check, so it only runs through scripts/measure-speed.sh, which makes the
/// media and a slow stand-in site. "ready" is when the TV can be given the stream; "playing" is
/// when Apple's player, on this Mac, has moved on from the start.
@Suite(.enabled(if: SpeedSetup.folder != nil, "Run by scripts/measure-speed.sh"), .serialized)
struct SpeedTests {
    private func pipeline(_ traffic: TVTraffic? = nil) throws -> StreamPipeline {
        var pipeline = StreamPipeline(tools: try #require(TestSupport.tools),
                                      folders: SessionFolders(root: try TestSupport.makeTemporaryDirectory()), host: "127.0.0.1")
        pipeline.traffic = traffic
        return pipeline
    }

    private func seconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = (ContinuousClock.now - start).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    /// Seconds until the player has played a little of `url`.
    @MainActor
    private func untilPlaying(_ url: URL) async -> Double {
        let start = ContinuousClock.now
        let player = AVPlayer(playerItem: AVPlayerItem(url: url))
        player.isMuted = true
        player.play()
        let first = 0.1
        while seconds(since: start) < 30 {
            let now = player.currentTime().seconds
            if player.timeControlStatus == .playing, now.isFinite, now > first {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        player.replaceCurrentItem(with: nil)
        return seconds(since: start)
    }

    private func report(_ name: String, _ samples: [(probe: Double, ready: Double, playing: Double)]) {
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        print(String(format: "SPEED %@ probe %.2f ready %.2f playing %.2f total %.2f",
                     name.padding(toLength: 30, withPad: " ", startingAt: 0), median(samples.map(\.probe)),
                     median(samples.map(\.ready)), median(samples.map(\.playing)),
                     median(samples.map { $0.probe + $0.ready + $0.playing })))
    }

    @Test(arguments: ["copy1080.mkv", "vp9_1080.webm", "vp9_4k.webm"])
    func aFile(_ name: String) async throws {
        let input = ResolvedInput.file(try #require(SpeedSetup.folder).appendingPathComponent(name))
        var opening: [(Double, Double, Double)] = []
        var jumping: [(Double, Double, Double)] = []
        for _ in 0..<SpeedSetup.rounds {
            let pipeline = try pipeline()
            var start = ContinuousClock.now
            let media = try await pipeline.probe(input)
            let probe = seconds(since: start)
            start = .now
            let first = try await pipeline.start(media)
            let ready = seconds(since: start)
            opening.append((probe, ready, await untilPlaying(first.url)))
            await first.stop()

            start = .now
            let second = try await pipeline.start(media, at: 65)
            let jumped = seconds(since: start)
            jumping.append((0, jumped, await untilPlaying(second.url)))
            await second.stop()
        }
        report("\(name) open", opening)
        report("\(name) jump", jumping)
    }

    /// Each round is a playback of its own, with nothing kept from the last.
    @Test func aSlowSite() async throws {
        let input = ResolvedInput(inputs: [.init(url: try #require(SpeedSetup.site), manifest: .hls)], title: "Site")
        var opening: [(Double, Double, Double)] = []
        var jumping: [(Double, Double, Double)] = []
        for _ in 0..<SpeedSetup.rounds {
            let proxy = try await WebProxy.start(serving: input)
            let pipeline = try pipeline(proxy.traffic)
            var start = ContinuousClock.now
            let media = try await pipeline.probe(proxy.input)
            let probe = seconds(since: start)
            start = .now
            let first = try await pipeline.start(media)
            let ready = seconds(since: start)
            opening.append((probe, ready, await untilPlaying(first.url)))
            start = .now
            first.session.pause()
            let second = try await pipeline.start(media, at: 305)
            let jumped = seconds(since: start)
            await first.stop()
            jumping.append((0, jumped, await untilPlaying(second.url)))
            await second.stop()
            proxy.stop()
        }
        report("slow site open", opening)
        report("slow site jump", jumping)
    }
}
