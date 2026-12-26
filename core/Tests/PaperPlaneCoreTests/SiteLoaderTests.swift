import Foundation
import Network
import os
import Testing
@testable import PaperPlaneCore

/// Each segment comes from the site once, the next ones ahead of being asked for, and nothing is
/// kept that could change or grow without end.
struct SiteLoaderTests {
    /// Six segments of `size` bytes and a playlist of them, ended by `ending`.
    private func site(size: Int = 5_000, ending: String = "#EXT-X-ENDLIST", extra: String = "") throws -> URL {
        let folder = try TestSupport.makeTemporaryDirectory()
        let lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:6"] + (0..<6).flatMap { ["#EXTINF:6.0,", extra, "seg\($0).ts"] } + [ending]
        try lines.filter { !$0.isEmpty }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent("index.m3u8"), atomically: true, encoding: .utf8)
        for index in 0..<6 {
            try Data(repeating: UInt8(index), count: size).write(to: folder.appendingPathComponent("seg\(index).ts"))
        }
        return folder
    }

    private struct Playing {
        var server: HLSServer
        var proxy: WebProxy
        var log: URL

        /// Fetches `name` through the proxy, as ffmpeg asks for a segment.
        func get(_ name: String) async throws -> (Data, Int) {
            try await SiteLoaderTests.get(name, beside: proxy.input.inputs[0].url)
        }

        func count(_ name: String) -> Int {
            WebProxyTests.requests(in: log).filter { $0.contains(" /\(name) ") }.count
        }

        func stop() {
            proxy.stop()
            server.stop()
        }
    }

    private static func get(_ name: String, beside base: URL) async throws -> (Data, Int) {
        var request = URLRequest(url: base.deletingLastPathComponent().appendingPathComponent(name))
        request.setValue("bytes=0-", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func play(_ folder: URL) async throws -> Playing {
        let log = try TestSupport.makeTemporaryDirectory().appendingPathComponent("requests.log")
        let server = try await HLSServer(directory: folder, log: log)
        return Playing(server: server, proxy: try await WebProxy.start(serving: WebProxyTests.web(server.url("index.m3u8"))), log: log)
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<600 where !condition() {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test func everythingIsFetchedOnceHoweverOftenItsAskedFor() async throws {
        let playing = try await play(try site())
        defer { playing.stop() }
        for _ in 0..<3 {
            #expect(String(decoding: try await playing.get("index.m3u8").0, as: UTF8.self).contains("seg5.ts"))
            let (segment, status) = try await playing.get("seg0.ts")
            #expect(status == 200 && segment == Data(repeating: 0, count: 5_000))
        }
        // Several at once share the one fetch too.
        let base = playing.proxy.input.inputs[0].url
        let sizes = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<5 {
                group.addTask { try await Self.get("seg4.ts", beside: base).0.count }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(sizes == Array(repeating: 5_000, count: 5))
        #expect(playing.count("index.m3u8") == 1 && playing.count("seg0.ts") == 1 && playing.count("seg4.ts") == 1)
    }

    @Test func theNextSegmentsAreFetchedAheadUnlessConversionIsFarAhead() async throws {
        let playing = try await play(try site())
        defer { playing.stop() }
        _ = try await playing.get("index.m3u8")
        _ = try await playing.get("seg1.ts")
        try await eventually { playing.count("seg3.ts") == 1 }
        #expect(playing.count("seg2.ts") == 1 && playing.count("seg3.ts") == 1 && playing.count("seg4.ts") == 0)

        playing.proxy.traffic.isRelaxed = true
        #expect(try await playing.get("seg3.ts").0.count == 5_000)
        try await Task.sleep(for: .milliseconds(500))
        #expect(playing.count("seg4.ts") == 0)
    }

    /// A master playlist is asked for by every run too, and it only names the others.
    @Test func aMasterPlaylistIsFetchedOnce() async throws {
        let folder = try site()
        try "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nindex.m3u8\n"
            .write(to: folder.appendingPathComponent("master.m3u8"), atomically: true, encoding: .utf8)
        let playing = try await play(folder)
        defer { playing.stop() }
        for _ in 0..<3 {
            #expect(String(decoding: try await playing.get("master.m3u8").0, as: UTF8.self).contains("index.m3u8"))
        }
        #expect(playing.count("master.m3u8") == 1)
    }

    /// After a jump, what was on its way for the old place is given up, and can be had again.
    @Test func movingGivesUpWhatWasFetchedAheadForTheOldPlace() async throws {
        let folder = try site()
        let playlist = folder.appendingPathComponent("index.m3u8")
        try String(contentsOf: playlist, encoding: .utf8).replacing("seg1.ts", with: "hang/60/seg1.ts")
            .write(to: playlist, atomically: true, encoding: .utf8)
        let playing = try await play(folder)
        defer { playing.stop() }
        _ = try await playing.get("index.m3u8")
        _ = try await playing.get("seg0.ts")
        try await eventually { playing.count("hang/60/seg1.ts") == 1 }
        _ = try await playing.get("seg4.ts")
        let base = playing.proxy.input.inputs[0].url
        let again = Task { try? await Self.get("hang/60/seg1.ts", beside: base) }
        try await eventually { playing.count("hang/60/seg1.ts") == 2 }
        #expect(playing.count("hang/60/seg1.ts") == 2)
        again.cancel()
    }

    /// A segment fetched too early can be refused where the same request a little later isn't.
    @Test func aSegmentThatFailedAheadOfTimeIsAskedForAgain() async throws {
        let folder = try site()
        let late = folder.appendingPathComponent("seg1.ts")
        let data = try Data(contentsOf: late)
        try FileManager.default.removeItem(at: late)
        let playing = try await play(folder)
        defer { playing.stop() }
        _ = try await playing.get("index.m3u8")
        _ = try await playing.get("seg0.ts")
        try await eventually { playing.count("seg1.ts") == 1 }
        #expect(playing.count("seg1.ts") == 1)
        try data.write(to: late)
        let (segment, status) = try await playing.get("seg1.ts")
        #expect(status == 200 && segment == data)
    }

    /// "Too many requests" is taken at its word: no more of them, and the remote can say why.
    @Test func aSiteThatHasHadEnoughIsLeftAlone() async throws {
        let folder = try site()
        let playlist = folder.appendingPathComponent("index.m3u8")
        try String(contentsOf: playlist, encoding: .utf8).replacing("seg", with: "status/429/seg")
            .write(to: playlist, atomically: true, encoding: .utf8)
        let playing = try await play(folder)
        defer { playing.stop() }
        _ = try await playing.get("index.m3u8")
        #expect(!playing.proxy.siteIsLimiting)
        for index in 0..<6 {
            #expect(try await playing.get("status/429/seg\(index).ts").1 == 429)
        }
        #expect(playing.proxy.siteIsLimiting && playing.proxy.siteRefused)
        let asked = WebProxyTests.requests(in: playing.log).filter { $0.contains("/status/429/") }.count
        #expect(asked <= 2) // the first, and the one fetched ahead beside it
    }

    /// A server that hands out a placeholder picture for every segment is found out at once.
    @Test func picturesInPlaceOfVideoAreNoticed() async throws {
        let folder = try site()
        let picture = Data("RIFF".utf8) + Data([64, 0, 0, 0]) + Data("WEBPVP8X".utf8) + Data(repeating: 0, count: 56)
        for index in 0..<6 {
            try picture.write(to: folder.appendingPathComponent("seg\(index).ts"))
        }
        let playing = try await play(folder)
        defer { playing.stop() }
        _ = try await playing.get("index.m3u8")
        for index in 0..<6 {
            #expect(try await playing.get("seg\(index).ts").1 == 404)
        }
        #expect(playing.proxy.siteSendsOnlyPictures)
        #expect(!SiteLoader.isPicture(Data(repeating: 0x47, count: 188)) && !SiteLoader.isPicture(Data()))
    }

    @Test(arguments: [("5", 5), ("99999", 3600), ("0", 1), ("Wed, 21 Oct 2026 07:28:00 GMT", 30), (nil, 30)] as [(String?, Int)])
    func howLongToWait(header: String?, seconds: Int) throws {
        let response = try #require(HTTPURLResponse(url: URL(string: "https://site.example")!, statusCode: 429, httpVersion: nil,
                                                    headerFields: header.map { ["Retry-After": $0] }))
        #expect(SiteLoader.retryAfter(response) == .seconds(seconds))
    }

    /// A live playlist changes, and a playlist of parts of one file would keep the whole file.
    @Test(arguments: [("", ""), ("#EXT-X-ENDLIST", "#EXT-X-BYTERANGE:100@0")])
    func liveAndPartedStreamsAreNeverKept(ending: String, extra: String) async throws {
        let playing = try await play(try site(ending: ending, extra: extra))
        defer { playing.stop() }
        for _ in 0..<2 {
            _ = try await playing.get("index.m3u8")
            _ = try await playing.get("seg0.ts")
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(playing.count("seg0.ts") == 2 && playing.count("seg1.ts") == 0)
        #expect(ending.isEmpty ? playing.count("index.m3u8") == 2 : true)
    }

    /// Read-ahead passes the same check as anything ffmpeg asks for.
    @Test func nothingLocalIsFetchedAheadForAWebStream() async throws {
        let folder = try site()
        let playlist = folder.appendingPathComponent("index.m3u8")
        let log = try TestSupport.makeTemporaryDirectory().appendingPathComponent("requests.log")
        let server = try await HLSServer(directory: folder, log: log)
        defer { server.stop() }
        try String(contentsOf: playlist, encoding: .utf8)
            .replacing("seg1.ts", with: "http://127.0.0.1:\(server.port)/seg1.ts")
            .write(to: playlist, atomically: true, encoding: .utf8)
        let input = WebProxyTests.web(URL(string: "http://localhost:\(server.port)/index.m3u8")!)
        let proxy = try await WebProxy.start(serving: input, isLocal: { $0 == "127.0.0.1" })
        let playing = Playing(server: server, proxy: proxy, log: log)
        defer { proxy.stop() }
        _ = try await playing.get("index.m3u8")
        #expect(try await playing.get("seg0.ts").0.count == 5_000)
        try await Task.sleep(for: .milliseconds(500))
        #expect(playing.count("seg1.ts") == 0)
    }

    @Test func stoppingEndsEverythingWithoutACrash() async throws {
        let playing = try await play(try site(size: 3_000_000))
        _ = try await playing.get("index.m3u8")
        let base = playing.proxy.input.inputs[0].url
        async let segment = try? Self.get("seg1.ts", beside: base)
        playing.proxy.stop()
        _ = await segment
        playing.server.stop()
    }
}

/// Downloads hold still while the TV fetches.
struct TVTrafficTests {
    private final class Recorder: Sendable {
        let events = OSAllocatedUnfairLock(initialState: [String]())
        var download: TVTraffic.Download {
            TVTraffic.Download(hold: { self.events.withLock { $0.append("hold") } },
                               release: { self.events.withLock { $0.append("release") } })
        }
        var seen: [String] { events.withLock { $0 } }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<600 where !condition() {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test func holdsFromTheFirstFetchToALittleAfterTheLast() async throws {
        let traffic = TVTraffic(linger: .seconds(1), longestHold: .seconds(60), rest: .zero)
        let (before, during, gone) = (Recorder(), Recorder(), Recorder())
        _ = traffic.add(before.download)
        traffic.remove(traffic.add(gone.download))
        traffic.fetchBegan()
        traffic.fetchBegan()
        _ = traffic.add(during.download)
        traffic.fetchEnded()
        traffic.fetchEnded()
        traffic.fetchBegan() // the next one, straight after
        #expect(before.seen == ["hold"] && during.seen == ["hold"])
        traffic.fetchEnded()
        try await eventually { before.seen.count == 2 }
        #expect(before.seen == ["hold", "release"] && during.seen == ["hold", "release"])
        #expect(gone.seen.isEmpty)
    }

    /// Quiet before the TV's first packets, until it has what it came for.
    @Test func anExpectedFetchIsHeldFor() async throws {
        let traffic = TVTraffic(linger: .seconds(1), longestHold: .seconds(60), rest: .zero)
        let recorder = Recorder()
        _ = traffic.add(recorder.download)
        traffic.expectFetch()
        #expect(recorder.seen == ["hold"])
        traffic.fetchBegan()
        traffic.fetchEnded()
        try await eventually { recorder.seen.count == 2 }
        #expect(recorder.seen == ["hold", "release"])
    }

    /// A TV that stops part-way through a segment, or never stops asking, doesn't stop the
    /// download for good: it goes on for a while before it's held again.
    @Test(arguments: [true, false])
    func aHoldEndsByItself(rests: Bool) async throws {
        let traffic = TVTraffic(linger: .zero, longestHold: .milliseconds(200), rest: rests ? .seconds(600) : .zero)
        let recorder = Recorder()
        _ = traffic.add(recorder.download)
        traffic.fetchBegan()
        try await eventually { recorder.seen.count == 2 }
        #expect(recorder.seen == ["hold", "release"])
        traffic.fetchEnded()
        traffic.fetchBegan()
        // Not held again while it rests; without a rest, straight away.
        #expect(rests ? recorder.seen.count == 2 : recorder.seen.dropFirst(2).first == "hold")
    }

    /// With enough in hand, the TV gets the Wi-Fi to itself for as long as a fetch takes it.
    @Test func aHoldLastsLongerWithVideoToSpare() async throws {
        let traffic = TVTraffic(linger: .zero, longestHold: .milliseconds(100), longestHoldWithSpare: .seconds(600), rest: .zero)
        let recorder = Recorder()
        _ = traffic.add(recorder.download)
        traffic.hasSpare = true
        traffic.fetchBegan()
        try await Task.sleep(for: .milliseconds(500))
        #expect(recorder.seen == ["hold"])
        traffic.hasSpare = false // the TV is catching up: the download can't wait
        try await eventually { recorder.seen.count == 2 }
        #expect(recorder.seen == ["hold", "release"])
    }

    /// Short segments have the TV asking every couple of seconds. Downloads get most of the time
    /// between, but a jump still has them hold at once.
    @Test func aBusyTVLeavesTimeForDownloads() async throws {
        let traffic = TVTraffic(linger: .milliseconds(500), longestHold: .seconds(60), rest: .zero)
        let recorder = Recorder()
        _ = traffic.add(recorder.download)
        traffic.fetchBegan()
        traffic.fetchEnded()
        try await eventually { recorder.seen.count == 2 }
        traffic.fetchBegan() // the next segment, soon after
        traffic.fetchEnded()
        #expect(recorder.seen == ["hold", "release"])
        traffic.expectFetch()
        #expect(recorder.seen == ["hold", "release", "hold"])
    }
}

/// The TV keeps its connections: opening one over busy Wi-Fi can take seconds.
struct KeptConnectionTests {
    /// Sends `requests` over one connection to `url`'s server and returns all that has come back
    /// once `isDone`, and whether the server has closed the connection by then. `then` runs when the
    /// answers so far end in `answered`.
    private func exchange(_ requests: String, with url: URL, answered: String, then: () -> Void = {},
                          until isDone: (_ closed: Bool) -> Bool) async throws -> (text: String, closed: Bool) {
        let port = NWEndpoint.Port(rawValue: UInt16(try #require(url.port)))!
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { connection.cancel() }
        let received = OSAllocatedUnfairLock(initialState: (text: "", closed: false))
        @Sendable func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                received.withLock {
                    $0.text += String(decoding: data ?? Data(), as: UTF8.self)
                    $0.closed = isComplete || error != nil
                }
                if !isComplete, error == nil { receive() }
            }
        }
        connection.start(queue: .global())
        connection.send(content: Data(requests.utf8), completion: .idempotent)
        receive()
        func wait(for condition: () -> Bool) async throws {
            for _ in 0..<600 where !condition() {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await wait { received.withLock { $0.text.hasSuffix(answered) } }
        then()
        try await wait { isDone(received.withLock { $0.closed }) }
        return received.withLock { $0 }
    }

    private func served() async throws -> StreamServer {
        let folder = try TestSupport.makeTemporaryDirectory()
        try Data("one".utf8).write(to: folder.appendingPathComponent("a.m4s"))
        try Data("two".utf8).write(to: folder.appendingPathComponent("b.m4s"))
        return try await StreamServer.start(serving: folder, on: "127.0.0.1")
    }

    private func get(_ name: String, on server: StreamServer, _ header: String = "") -> String {
        "GET \(server.url(for: name).path()) HTTP/1.1\r\nHost: x\r\n\(header)\r\n"
    }

    @Test func answersOneRequestAfterAnotherOnOneConnection() async throws {
        let server = try await served()
        defer { server.stop() }
        // Both at once: the second waits its turn.
        let (text, closed) = try await exchange(get("a.m4s", on: server) + get("missing.m4s", on: server)
                                                + get("b.m4s", on: server), with: server.baseURL,
                                                answered: "two", until: { _ in true })
        #expect(text.components(separatedBy: "HTTP/1.1 200 OK").count == 3 && text.contains("404 Not Found"))
        #expect(text.contains("\r\n\r\none") && text.hasSuffix("\r\n\r\ntwo") && !closed)
    }

    @Test func closesWhenAskedToAndWhenItStops() async throws {
        let server = try await served()
        let asked = try await exchange(get("a.m4s", on: server, "Connection: close\r\n"), with: server.baseURL,
                                       answered: "one", until: { $0 })
        #expect(asked.text.hasSuffix("one") && asked.closed)
        let stopped = try await exchange(get("a.m4s", on: server), with: server.baseURL, answered: "one",
                                         then: { server.stop() }, until: { $0 })
        #expect(stopped.text.hasSuffix("one") && stopped.closed)
    }

    @Test(arguments: [("HTTP/1.1", nil, true), ("HTTP/1.1", "Close", false), ("HTTP/1.0", nil, false),
                      ("HTTP/1.0", "Keep-Alive", true)] as [(String, String?, Bool)])
    func whoKeepsAConnection(version: String, header: String?, keeps: Bool) {
        #expect(FileResponder.keepsConnection(version: Substring(version), header) == keeps)
    }
}
