import Foundation
import os

/// One response from the site, kept while it arrives, for every reader that wants it.
final class SharedResponse: Sendable {
    private struct State {
        var head: HTTPURLResponse?
        var data = Data()
        var ended = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The status and headers, or nil if the site never answered.
    func head() async -> HTTPURLResponse? {
        await wait { $0.head != nil || $0.ended }
        return state.withLock { $0.head }
    }

    /// What has arrived past `offset`, waiting for more if need be; nil at the end.
    func bytes(after offset: Int) async -> Data? {
        await wait { $0.data.count > offset || $0.ended }
        return state.withLock { $0.data.count > offset ? $0.data.subdata(in: offset..<$0.data.count) : nil }
    }

    var size: Int {
        state.withLock { $0.data.count }
    }

    func answered(_ head: HTTPURLResponse) {
        update { $0.head = head }
    }

    func received(_ chunk: Data) {
        update { $0.data += chunk }
    }

    func finished() {
        update { $0.ended = true }
    }

    private func update(_ change: @Sendable (inout State) -> Void) {
        let waiting = state.withLock { state in
            change(&state)
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    private func wait(until ready: @escaping @Sendable (State) -> Bool) async {
        while !state.withLock({ ready($0) }) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let goOn = state.withLock { state in
                    if ready(state) { return true }
                    state.waiting.append(continuation)
                    return false
                }
                if goOn {
                    continuation.resume()
                }
            }
        }
    }
}

/// Fetches a stream's playlists and segments from its site: over connections it keeps open, the
/// next segments ahead of being asked for, and each one once. Starting a video or moving in it
/// runs ffprobe and ffmpeg several times over the same few segments, one after another; a site
/// that takes seconds over each made that ten seconds and more.
///
/// Only on-demand HLS: a live playlist changes, and a single file could be any size.
actor SiteLoader {
    struct Key: Hashable {
        var url: String
        var input: Int
        var range: String?
    }

    private struct Entry {
        var response: SharedResponse
        var isReadAhead: Bool
        /// The one fetching it, while it is.
        var load: UUID?
        var isComplete = false
        var used: Int
        /// The first segment: every ffprobe and ffmpeg run opens it.
        var isFirst: Bool
    }

    private struct Playlist {
        var rewritten: Data
        var fetched: ContinuousClock.Instant
    }

    /// What's kept beyond the first segments: enough for the runs that make up one start.
    static let maximumKept = 48 << 20
    /// A site asking for no more than this is waited for; ffmpeg gives up after 30 seconds.
    static let shortWait = Duration.seconds(10)
    /// A playlist's links expire, so an old one is asked for again.
    static let playlistLifetime = Duration.seconds(600)

    nonisolated let session = SharedSession()
    nonisolated let traffic: TVTraffic
    /// The request for an address, once it has passed the proxy's checks; nil if it doesn't.
    private let request: @Sendable (URL, Int, String?) async -> URLRequest?
    private var entries: [Key: Entry] = [:]
    private var playlists: [Key: Playlist] = [:]
    /// Each segment's place among its playlist's.
    private var places: [String: (segments: [URL], index: Int)] = [:]
    /// Hosts that have had too many requests, and until when.
    private var limits: [String: ContinuousClock.Instant] = [:]
    /// How many segments turned out to be a picture and nothing else.
    private var pictures = 0
    private var uses = 0
    private var lastFetch: (ended: ContinuousClock.Instant, took: Duration)?
    private var loads: [UUID: Task<Void, Never>] = [:]

    init(traffic: TVTraffic, request: @escaping @Sendable (URL, Int, String?) async -> URLRequest?) {
        self.traffic = traffic
        self.request = request
    }

    nonisolated func stop() {
        session.stop()
        Task { await cancelLoads() }
    }

    private func cancelLoads() {
        loads.values.forEach { $0.cancel() }
        entries = [:]
    }

    // MARK: - Playlists

    func playlist(_ key: Key) -> Data? {
        guard let kept = playlists[key], ContinuousClock.now - kept.fetched < Self.playlistLifetime else { return nil }
        return kept.rewritten
    }

    /// Keeps `rewritten` and learns the order of its `segments`.
    func keep(_ rewritten: Data, for key: Key, segments: [URL]) {
        playlists[key] = Playlist(rewritten: rewritten, fetched: .now)
        for (index, segment) in segments.enumerated() {
            places["\(key.input) \(segment.absoluteString)"] = (segments, index)
        }
    }

    /// The site refused a request: the links in its playlists have expired.
    func forgetPlaylists() {
        playlists = [:]
    }

    // MARK: - Pictures in place of video

    /// Some servers answer every segment with a tiny picture. After two of those the rest aren't
    /// worth asking for: ffmpeg would go through all of them, for half a minute.
    var sendsOnlyPictures: Bool {
        pictures >= 2
    }

    func foundPicture() {
        pictures += 1
    }

    /// Whether `body`, all there is of a segment, is a picture: WebP, PNG, GIF or JPEG.
    static func isPicture(_ body: Data) -> Bool {
        body.starts(with: Data("RIFF".utf8)) && body.dropFirst(8).starts(with: Data("WEBP".utf8))
            || body.starts(with: [0x89, 0x50, 0x4E, 0x47]) || body.starts(with: Data("GIF8".utf8))
            || body.starts(with: [0xFF, 0xD8, 0xFF])
    }

    // MARK: - Segments

    /// The response for the segment `key` names, from here or from the site, and the next ones on
    /// their way; nil if `key` isn't a segment of a playlist this has seen. `afresh` when a
    /// fetched-ahead one turned out bad.
    func segment(_ key: Key, at url: URL, afresh: Bool = false) -> (response: SharedResponse, wasReadAhead: Bool)? {
        guard key.range == nil || key.range == "bytes=0-", let place = places["\(key.input) \(key.url)"] else { return nil }
        if afresh {
            entries[key] = nil
        }
        dropReadAhead(input: key.input, segments: place.segments, awayFrom: place.index)
        uses += 1
        let known = entries[key]
        entries[key]?.used = uses
        entries[key]?.isReadAhead = false
        let response = known?.response ?? load(key, at: url, isReadAhead: false, isFirst: place.index == 0)
        // Opening the first segment again is a new run looking at the stream, which may be about
        // to go anywhere in it.
        if place.index > 0 || known == nil, !traffic.isRelaxed {
            let ahead = place.index == 0 ? 1 : 2
            for next in place.segments.dropFirst(place.index + 1).prefix(ahead) {
                let nextKey = Key(url: next.absoluteString, input: key.input, range: key.range)
                if entries[nextKey] == nil {
                    _ = load(nextKey, at: next, isReadAhead: true, isFirst: false)
                }
            }
        }
        return (response, known?.isReadAhead ?? false)
    }

    /// Playback moved: what was being fetched ahead for the old place would only slow the new one.
    private func dropReadAhead(input: Int, segments: [URL], awayFrom index: Int) {
        for (key, entry) in entries where entry.isReadAhead && !entry.isComplete && key.input == input {
            guard let place = places["\(input) \(key.url)"], place.segments.first == segments.first,
                  !(index...index + 2).contains(place.index) else { continue }
            entry.load.flatMap { loads[$0] }?.cancel()
            entries[key] = nil
        }
    }

    private func load(_ key: Key, at url: URL, isReadAhead: Bool, isFirst: Bool) -> SharedResponse {
        let response = SharedResponse()
        let id = UUID()
        entries[key] = Entry(response: response, isReadAhead: isReadAhead, load: id, used: uses, isFirst: isFirst)
        loads[id] = Task {
            await leaveAGap()
            let started = ContinuousClock.now
            let succeeded = await fetch(key, at: url, into: response)
            response.finished()
            lastFetch = (.now, .now - started)
            loads[id] = nil
            guard entries[key]?.response === response else { return }
            if succeeded {
                entries[key]?.isComplete = true
                entries[key]?.load = nil
                makeRoom()
            } else {
                entries[key] = nil // the next to ask gets another try
            }
        }
        return response
    }

    private func fetch(_ key: Key, at url: URL, into response: SharedResponse) async -> Bool {
        guard let request = await request(url, key.input, key.range), !Task.isCancelled else { return false }
        let host = url.host() ?? ""
        if let until = limits[host], ContinuousClock.now < until {
            // Asking on would only make the site's patience run out for longer.
            if let answer = HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: nil) {
                response.answered(answer)
            }
            return false
        }
        guard var (head, fetch) = try? await UpstreamFetch.start(request, redirects: .handBack, on: session) else { return false }
        if head.statusCode == 429 {
            let wait = Self.retryAfter(head)
            if wait <= Self.shortWait {
                fetch.cancel()
                try? await Task.sleep(for: wait)
                guard let again = try? await UpstreamFetch.start(request, redirects: .handBack, on: session) else { return false }
                (head, fetch) = again
            }
            if head.statusCode == 429 {
                limits[host] = .now + Self.retryAfter(head)
            }
        }
        let started = fetch
        let id = traffic.add(TVTraffic.Download(hold: { started.hold() }, release: { started.release() }))
        defer {
            traffic.remove(id)
            started.cancel()
        }
        response.answered(head)
        do {
            for try await chunk in started.body {
                response.received(chunk)
            }
        } catch {
            return false
        }
        return (200..<300).contains(head.statusCode)
    }

    /// How long a site that answers "too many requests" wants to be left alone.
    static func retryAfter(_ response: HTTPURLResponse) -> Duration {
        let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) } ?? 30
        return .seconds(min(max(seconds, 1), 3600))
    }

    /// With plenty converted, fetches about a quarter of the time: still several times as fast as
    /// the video plays.
    private func leaveAGap() async {
        guard let lastFetch else { return }
        let gap = min(max(lastFetch.took * 3, .seconds(1)), .seconds(4))
        while traffic.isRelaxed, ContinuousClock.now < lastFetch.ended + gap, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// With plenty converted, waits up to `gap` before asking for more.
    nonisolated func leaveAGap(of gap: Duration) async {
        let until = ContinuousClock.now + gap
        while traffic.isRelaxed, ContinuousClock.now < until, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func makeRoom() {
        var kept = entries.filter { $0.value.isComplete && !$0.value.isFirst }.sorted { $0.value.used < $1.value.used }
        var total = kept.reduce(0) { $0 + $1.value.response.size }
        while total > Self.maximumKept, !kept.isEmpty {
            let (key, entry) = kept.removeFirst()
            total -= entry.response.size
            entries[key] = nil
        }
    }
}
