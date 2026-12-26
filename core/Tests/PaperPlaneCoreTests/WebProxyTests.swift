import Foundation
import Testing
@testable import PaperPlaneCore

/// ffmpeg reads web streams through the proxy (security review, Plan 4): the site's cookie goes
/// only to the site, and nothing reaches the Mac or the local network unless the stream lives
/// there. scripts/serve-hls.py plays the sites; it answers as 127.0.0.1 and as localhost, which
/// count as two hosts of two sites.
@Suite(.enabled(if: TestSupport.hasMedia, "Needs ffmpeg (brew install ffmpeg) and scripts/make-test-media.sh"), .takesTurns)
struct WebProxyTests {
    /// A folder holding the test clip's MPEG-TS segments, and `playlist` naming them as `segment(i)`.
    static func site(playlist name: String = "index.m3u8", segment: (Int) -> String) async throws -> URL {
        let folder = try await WebInputTests.makeHLS(live: false)
        let count = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".ts") }.count
        let lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:3"]
            + (0..<count).flatMap { ["#EXTINF:2.0,", segment($0)] } + ["#EXT-X-ENDLIST"]
        try lines.joined(separator: "\n").write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        return folder
    }

    static func requests(in log: URL) -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    static func web(_ url: URL) -> ResolvedInput {
        ResolvedInput(inputs: [.init(url: url, headers: ["Cookie": "session=secret", "Referer": "https://site.example/"])],
                      title: "Web")
    }

    @Test func passesTheCookieOnlyToTheStreamsOwnSite() async throws {
        let tools = try #require(TestSupport.tools)
        let log = try TestSupport.makeTemporaryDirectory().appendingPathComponent("requests.log")
        // An "ad" on another host: localhost, where the playlist is on 127.0.0.1.
        let folder = try await Self.site { index in "http://localhost:\(Self.placeholderPort)/seg\(index).ts" }
        let server = try await HLSServer(directory: folder, log: log)
        defer { server.stop() }
        let port = server.port
        try Self.fillInPort(port, in: folder.appendingPathComponent("index.m3u8"))

        let proxy = try await WebProxy.start(serving: Self.web(server.url("index.m3u8")))
        defer { proxy.stop() }
        let info = try await MediaProbe(tools: tools).probe(proxy.input)
        #expect(info.video.count == 1)
        let requests = Self.requests(in: log)
        #expect(requests.contains { $0.hasPrefix("127.0.0.1:\(port) /index.m3u8 cookie=session=secret") })
        #expect(requests.contains { $0.hasPrefix("localhost:\(port) /seg0.ts cookie=None") })
        #expect(!requests.contains { $0.hasPrefix("localhost") && $0.contains("secret") })
        #expect(proxy.input.inputs[0].headers.isEmpty) // ffmpeg itself never sees the cookie
    }

    /// A token-authed stream's Authorization goes the way the cookie does: to the stream's own site,
    /// and to no other host its playlist names. The test site logs the header it was sent.
    @Test func authorizationIsWithheldCrossSite() async throws {
        let tools = try #require(TestSupport.tools)
        let log = try TestSupport.makeTemporaryDirectory().appendingPathComponent("requests.log")
        // An "ad" on another host: localhost, where the playlist is on 127.0.0.1.
        let folder = try await Self.site { index in "http://localhost:\(Self.placeholderPort)/seg\(index).ts" }
        let server = try await HLSServer(directory: folder, log: log)
        defer { server.stop() }
        let port = server.port
        try Self.fillInPort(port, in: folder.appendingPathComponent("index.m3u8"))

        var input = Self.web(server.url("index.m3u8"))
        input.inputs[0].headers["Authorization"] = "Bearer \(Self.token)"
        let proxy = try await WebProxy.start(serving: input)
        defer { proxy.stop() }
        let info = try await MediaProbe(tools: tools).probe(proxy.input)
        #expect(info.video.count == 1)
        let requests = Self.requests(in: log)
        #expect(requests.contains { $0.hasPrefix("127.0.0.1:\(port) /index.m3u8") && $0.hasSuffix("authorization=Bearer \(Self.token)") })
        let crossSite = requests.filter { $0.hasPrefix("localhost") }
        #expect(!crossSite.isEmpty) // the "ad" was fetched, so the check below isn't vacuous
        #expect(crossSite.allSatisfy { $0.hasSuffix("authorization=None") })
        #expect(!crossSite.contains { $0.contains(Self.token) })
        #expect(proxy.input.inputs[0].headers.isEmpty) // ffmpeg itself never sees the token
    }

    /// The same token, with the segments on the stream's own site, comes with every one of them.
    @Test func authorizationReachesTheStreamsOwnSegments() async throws {
        let tools = try #require(TestSupport.tools)
        let log = try TestSupport.makeTemporaryDirectory().appendingPathComponent("requests.log")
        let folder = try await Self.site { index in "seg\(index).ts" }
        let server = try await HLSServer(directory: folder, log: log)
        defer { server.stop() }
        var input = Self.web(server.url("index.m3u8"))
        input.inputs[0].headers["Authorization"] = "Bearer \(Self.token)"
        let proxy = try await WebProxy.start(serving: input)
        defer { proxy.stop() }
        let info = try await MediaProbe(tools: tools).probe(proxy.input)
        #expect(info.video.count == 1)
        let segments = Self.requests(in: log).filter { $0.contains("/seg") }
        #expect(!segments.isEmpty)
        #expect(segments.allSatisfy { $0.hasSuffix("authorization=Bearer \(Self.token)") })
    }

    /// A page's playlist naming the router, or a service on the Mac, gets nowhere (SSRF).
    @Test func refusesLocalAddressesForAStreamThatIsNt() async throws {
        let tools = try #require(TestSupport.tools)
        let log = try TestSupport.makeTemporaryDirectory().appendingPathComponent("requests.log")
        let folder = try await Self.site { index in "http://127.0.0.1:\(Self.placeholderPort)/seg\(index).ts" }
        let server = try await HLSServer(directory: folder, log: log)
        defer { server.stop() }
        try Self.fillInPort(server.port, in: folder.appendingPathComponent("index.m3u8"))
        // The stream is on "localhost", taken here for a site on the internet; 127.0.0.1 is local.
        let proxy = try await WebProxy.start(serving: Self.web(URL(string: "http://localhost:\(server.port)/index.m3u8")!),
                                             isLocal: { $0 == "127.0.0.1" })
        defer { proxy.stop() }
        _ = try? await MediaProbe(tools: tools).probe(proxy.input)
        let requests = Self.requests(in: log)
        #expect(requests.contains { $0.hasPrefix("localhost:\(server.port) /index.m3u8") })
        #expect(!requests.contains { $0.hasPrefix("127.0.0.1") })
    }

    /// yt-dlp's answer for a page on the internet names a file on the local network: the page's
    /// address decides, so it isn't fetched (Milestone 4, decision 12).
    @Test func aPublicPageCantReachTheLocalNetwork() async throws {
        let tools = try #require(TestSupport.tools)
        let log = try TestSupport.makeTemporaryDirectory().appendingPathComponent("requests.log")
        let server = try await HLSServer(directory: TestSupport.mediaDirectory, log: log)
        defer { server.stop() }
        var input = Self.web(server.url("h264_aac.mp4"))
        input.page = URL(string: "https://videos.example/watch/1")!
        let proxy = try await WebProxy.start(serving: input, isLocal: { $0 == "127.0.0.1" })
        defer { proxy.stop() }
        await #expect(throws: MediaProbeError.self) { try await MediaProbe(tools: tools).probe(proxy.input) }
        #expect(Self.requests(in: log).isEmpty)
    }

    /// YouTube slows down a request for a whole file, so it's asked for in pieces. This site refuses
    /// longer ones outright, and redirects to where the file is.
    @Test func asksForAFileInChunksOfTheSizeTheSiteWants() async throws {
        let log = try TestSupport.makeTemporaryDirectory().appendingPathComponent("requests.log")
        let server = try await HLSServer(directory: TestSupport.mediaDirectory, log: log)
        defer { server.stop() }
        let file = try Data(contentsOf: TestSupport.media("h264_aac.mp4"))
        let size = file.count / 3 + 1
        let there = "127.0.0.1:\(server.port)"
        var input = Self.web(server.url("redirect/\(there)/ranges/\(size)/h264_aac.mp4"))
        input.inputs[0].chunkSize = size
        let proxy = try await WebProxy.start(serving: input)
        defer { proxy.stop() }

        func read(from start: Int) async throws -> (body: Data, response: HTTPURLResponse) {
            var request = URLRequest(url: proxy.input.inputs[0].url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
            let (body, response) = try await URLSession.shared.data(for: request)
            return (body, try #require(response as? HTTPURLResponse))
        }
        let whole = try await read(from: 0)
        #expect(whole.body == file)
        #expect(whole.response.statusCode == 206)
        #expect(whole.response.value(forHTTPHeaderField: "Content-Range") == "bytes 0-\(file.count - 1)/\(file.count)")
        let ranges = Self.requests(in: log).compactMap { line in line.firstRange(of: /range=.*/).map { String(line[$0]) } }
        #expect(ranges == [0, size, size * 2].map { "range=bytes=\($0)-\(min($0 + size, file.count) - 1)" })
        // It's asked for with what the site expects, where it was found the first time.
        #expect(Self.requests(in: log).allSatisfy { $0.contains("cookie=session=secret") })
        #expect(Self.requests(in: log).filter { $0.contains("/redirect/") }.count == 1)

        // From another place, and from there again: ffprobe, then ffmpeg. The beginning is kept.
        let some = try await read(from: 1000)
        #expect(some.body == file.dropFirst(1000))
        let asked = Self.requests(in: log).count
        let again = try await read(from: 1000)
        #expect(again.body == file.dropFirst(1000))
        #expect(Self.requests(in: log).count <= asked + 1)
    }

    @Test func chunksStillPassTheChecks() async throws {
        let log = try TestSupport.makeTemporaryDirectory().appendingPathComponent("requests.log")
        let folder = try TestSupport.makeTemporaryDirectory()
        try "#EXTM3U\n#EXTINF:2,\nhttp://127.0.0.1/secret.ts\n#EXT-X-ENDLIST\n"
            .write(to: folder.appendingPathComponent("video.bin"), atomically: true, encoding: .utf8)
        let server = try await HLSServer(directory: folder, log: log)
        defer { server.stop() }
        func body(_ path: String, isLocal: @escaping @Sendable (String) -> Bool = { _ in false }) async throws -> String {
            var input = Self.web(URL(string: "http://localhost:\(server.port)/\(path)")!)
            input.inputs[0].chunkSize = 1 << 20
            let proxy = try await WebProxy.start(serving: input, isLocal: isLocal)
            defer { proxy.stop() }
            var request = URLRequest(url: proxy.input.inputs[0].url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("bytes=0-", forHTTPHeaderField: "Range")
            return String(decoding: try await URLSession.shared.data(for: request).0, as: UTF8.self)
        }
        // A redirect to this Mac isn't followed.
        _ = try await body("redirect/127.0.0.1:\(server.port)/ranges/9999999/video.bin", isLocal: { $0 == "127.0.0.1" })
        #expect(!Self.requests(in: log).contains { $0.hasPrefix("127.0.0.1") })
        // A playlist under another name still has its addresses rewritten.
        let playlist = try await body("ranges/9999999/video.bin")
        #expect(!playlist.contains("http://127.0.0.1/secret.ts"))
    }

    @Test func aSiteThatIgnoresRangesStillPlays() async throws {
        let tools = try #require(TestSupport.tools)
        let server = try await HLSServer(directory: TestSupport.mediaDirectory)
        defer { server.stop() }
        var input = Self.web(server.url("h264_aac.mp4"))
        input.inputs[0].chunkSize = 1 << 20
        let proxy = try await WebProxy.start(serving: input)
        defer { proxy.stop() }
        #expect(try await MediaProbe(tools: tools).probe(proxy.input).video.count == 1)
    }

    /// A page on the NAS still plays the NAS's video.
    @Test func aLocalPageStillPlaysFromTheLocalNetwork() async throws {
        let tools = try #require(TestSupport.tools)
        let server = try await HLSServer(directory: TestSupport.mediaDirectory)
        defer { server.stop() }
        var input = Self.web(server.url("h264_aac.mp4"))
        input.page = URL(string: "http://127.0.0.1:\(server.port)/videos.html")!
        let proxy = try await WebProxy.start(serving: input, isLocal: { $0 == "127.0.0.1" })
        defer { proxy.stop() }
        let info = try await MediaProbe(tools: tools).probe(proxy.input)
        #expect(info.video.count == 1)
    }

    /// A redirect is a new request, and passes the same checks.
    @Test func checksWhereARedirectGoes() async throws {
        let tools = try #require(TestSupport.tools)
        let log = try TestSupport.makeTemporaryDirectory().appendingPathComponent("requests.log")
        let server = try await HLSServer(directory: TestSupport.mediaDirectory, log: log)
        defer { server.stop() }
        let toLocal = URL(string: "http://localhost:\(server.port)/redirect/127.0.0.1:\(server.port)/h264_aac.mp4")!
        let proxy = try await WebProxy.start(serving: Self.web(toLocal), isLocal: { $0 == "127.0.0.1" })
        defer { proxy.stop() }
        await #expect(throws: MediaProbeError.self) { try await MediaProbe(tools: tools).probe(proxy.input) }
        #expect(!Self.requests(in: log).contains { $0.hasPrefix("127.0.0.1") })

        // Redirects that stay allowed are followed, with the file fetched in ranges as ffmpeg asks.
        let allowed = try await WebProxy.start(serving: Self.web(server.url("redirect/localhost:\(server.port)/h264_aac.mp4")))
        defer { allowed.stop() }
        let info = try await MediaProbe(tools: tools).probe(allowed.input)
        #expect(info.duration.map { abs($0 - 10) < 0.5 } == true)
    }

    /// A playlist under another name, as some sites serve them, is rewritten all the same.
    @Test func rewritesAPlaylistWhateverItsName() async throws {
        let tools = try #require(TestSupport.tools)
        let log = try TestSupport.makeTemporaryDirectory().appendingPathComponent("requests.log")
        let folder = try await Self.site(playlist: "playlist") { index in "http://127.0.0.1:\(Self.placeholderPort)/seg\(index).ts" }
        let server = try await HLSServer(directory: folder, log: log)
        defer { server.stop() }
        try Self.fillInPort(server.port, in: folder.appendingPathComponent("playlist"))
        let proxy = try await WebProxy.start(serving: Self.web(server.url("playlist")))
        defer { proxy.stop() }
        let info = try await MediaProbe(tools: tools).probe(proxy.input)
        #expect(info.video.count == 1)
        // Every segment came through the proxy, with the cookie (same host).
        #expect(Self.requests(in: log).filter { $0.contains("/seg") }.allSatisfy { $0.contains("secret") })
    }

    @Test func passesOnASitesRefusal() async throws {
        let tools = try #require(TestSupport.tools)
        let server = try await HLSServer(directory: TestSupport.mediaDirectory)
        defer { server.stop() }
        let proxy = try await WebProxy.start(serving: Self.web(server.url("status/403/h264_aac.mp4")))
        defer { proxy.stop() }
        do {
            _ = try await MediaProbe(tools: tools).probe(proxy.input)
            Issue.record("probed a refused stream")
        } catch {
            #expect(SiteRefusal.isRefusal(error), "\(error)")
        }
    }

    /// Playlists are written before the server's port is known.
    static let placeholderPort = 1

    /// A stand-in for an access token: it must never reach a host that isn't the stream's.
    static let token = "tok3n-xyz-0123"

    static func fillInPort(_ port: Int, in playlist: URL) throws {
        let text = try String(contentsOf: playlist, encoding: .utf8)
            .replacingOccurrences(of: ":\(placeholderPort)/", with: ":\(port)/")
        try text.write(to: playlist, atomically: true, encoding: .utf8)
    }
}
