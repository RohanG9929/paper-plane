import Foundation
import Network
import os

/// ffmpeg's only way to the web (security review, Plan 4). ffmpeg reads a web stream from this
/// proxy on 127.0.0.1, which fetches each request itself:
/// - the site's cookie, referer, origin and authorization go only to the stream's own site, never
///   to hosts its playlist names elsewhere;
/// - nothing on this Mac or the local network is fetched unless the stream itself is there;
/// - each playlist's addresses point back here, and redirects go back to ffmpeg rewritten, so
///   every hop passes the same checks.
public final class WebProxy: Sendable {
    /// The input as ffmpeg sees it: proxied addresses, and no headers.
    public let input: ResolvedInput
    /// Shared with the server the TV fetches from, whose requests go first.
    public let traffic: TVTraffic
    private let loader: SiteLoader
    private let listener: NWListener
    private let refusals: OSAllocatedUnfairLock<Bool>
    private let blocked: OSAllocatedUnfairLock<Bool>
    private let limiting: OSAllocatedUnfairLock<Bool>
    private let pictures: OSAllocatedUnfairLock<Bool>
    private static let log = Logger(subsystem: "dev.paperplane.app", category: "proxy")
    /// A manifest larger than this isn't one Paper Plane will read.
    static let maximumManifest = 16 << 20
    private static let hlsType = "application/vnd.apple.mpegurl"

    private init(input: ResolvedInput, traffic: TVTraffic, loader: SiteLoader, listener: NWListener, refusals: OSAllocatedUnfairLock<Bool>,
                 blocked: OSAllocatedUnfairLock<Bool>, limiting: OSAllocatedUnfairLock<Bool>,
                 pictures: OSAllocatedUnfairLock<Bool>) {
        self.input = input
        self.traffic = traffic
        self.loader = loader
        self.listener = listener
        self.refusals = refusals
        self.blocked = blocked
        self.limiting = limiting
        self.pictures = pictures
    }

    /// Whether the site has refused a request (401, 403 or 410): an expired link; or had too many
    /// (429). ffmpeg skips segments it can't get and finishes early without saying why; this says why.
    public var siteRefused: Bool {
        refusals.withLock { $0 }
    }

    /// Whether the site has said there are too many requests: a fresh link won't help, waiting will.
    public var siteIsLimiting: Bool {
        limiting.withLock { $0 }
    }

    /// Whether the site sends tiny pictures in place of the video's segments.
    public var siteSendsOnlyPictures: Bool {
        pictures.withLock { $0 }
    }

    /// Whether a manifest was refused because an address in it would have reached ffmpeg unproxied
    /// (an encoding the rewriter can't safely neutralise). The stream is blocked, not broken; the
    /// remote says so rather than leaving a bare failure.
    public var blockedUnsafeManifest: Bool {
        blocked.withLock { $0 }
    }

    /// Serves `original`'s web inputs; local files pass through unchanged.
    public static func start(serving original: ResolvedInput) async throws -> WebProxy {
        try await start(serving: original, isLocal: LocalAddresses.isLocal, allowsLocal: LocalAddresses.isWhollyLocal)
    }

    /// The input a proxied request belongs to: its host, the headers the site expects, and
    /// whether the stream itself (or the page it was found on) is on this Mac or the local network.
    private struct Origin: Sendable {
        var host: String
        var headers: [String: String]
        var isLocal: Bool
        var chunkSize: Int?
    }

    /// `isLocal` says whether a host is on this Mac or the local network, and `allowsLocal` whether
    /// a stream's (or page's) host is wholly there, which lets its fetches be local too (tests
    /// stand in for both).
    static func start(serving original: ResolvedInput, isLocal: @escaping @Sendable (String) -> Bool,
                      allowsLocal: (@Sendable (String) -> Bool)? = nil) async throws -> WebProxy {
        let allowsLocal = allowsLocal ?? isLocal
        // A page's own address, not what yt-dlp found on it, decides (Milestone 4, decision 12).
        var pageIsLocal: Bool?
        if let page = original.page {
            let host = page.host() ?? ""
            pageIsLocal = await offThePool { allowsLocal(host) }
        }
        var origins: [Origin] = []
        for item in original.inputs {
            let host = item.url.host() ?? ""
            let local = if let pageIsLocal { pageIsLocal } else { await offThePool { allowsLocal(host) } }
            origins.append(Origin(host: host, headers: item.headers, isLocal: local, chunkSize: item.chunkSize))
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        let route = OSAllocatedUnfairLock<ProxyRoute?>(initialState: nil)
        let refusals = OSAllocatedUnfairLock(initialState: false)
        let blocked = OSAllocatedUnfairLock(initialState: false)
        let limiting = OSAllocatedUnfairLock(initialState: false)
        let pictures = OSAllocatedUnfairLock(initialState: false)
        let queue = DispatchQueue(label: "dev.paperplane.web-proxy")
        let traffic = TVTraffic()
        let loader = SiteLoader(traffic: traffic) { [origins] url, index, range in
            await request(for: url, range: range, origin: origins[index], isLocal: isLocal)
        }
        let files = ChunkedFiles()
        listener.newConnectionHandler = { [origins] connection in
            connection.start(queue: queue)
            guard let route = route.withLock({ $0 }) else {
                connection.cancel()
                return
            }
            Task {
                await handle(connection, route: route, origins: origins, isLocal: isLocal, loader: loader, files: files,
                             refusals: refusals, blocked: blocked, limiting: limiting,
                             pictures: pictures)
            }
        }
        try await listener.startAndWaitUntilReady(queue: queue)
        guard let port = listener.port, let base = URL(string: "http://127.0.0.1:\(port.rawValue)/\(token)/") else {
            listener.cancel()
            throw NWError.posix(.EADDRNOTAVAIL)
        }
        let proxyRoute = ProxyRoute(base: base)
        route.withLock { $0 = proxyRoute }
        let inputs = original.inputs.enumerated().map { index, item in
            guard !item.url.isFileURL, let proxied = proxyRoute.proxied(item.url, input: index) else { return item }
            return ResolvedInput.Input(url: proxied, manifest: item.manifest)
        }
        return WebProxy(input: ResolvedInput(inputs: inputs, title: original.title, page: original.page), traffic: traffic,
                        loader: loader, listener: listener, refusals: refusals, blocked: blocked,
                        limiting: limiting, pictures: pictures)
    }

    public func stop() {
        listener.cancel()
        loader.stop()
    }

    // MARK: - One request

    /// The request for `upstream` with the headers the site expects, or nil for an address on this
    /// Mac or the local network that a web stream named.
    private static func request(for upstream: URL, range: String?, origin: Origin,
                                isLocal: @escaping @Sendable (String) -> Bool) async -> URLRequest? {
        guard let host = upstream.host() else { return nil }
        if !origin.isLocal, await offThePool({ isLocal(host) }) {
            log.error("Refused a local address a web stream named")
            return nil
        }
        // A site silent for 20 seconds is given up on (ffmpeg's own limit is 30).
        var outgoing = URLRequest(url: upstream, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        outgoing.httpShouldHandleCookies = false
        outgoing.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range {
            outgoing.setValue(range, forHTTPHeaderField: "Range")
        }
        let sameSite = Site.same(host, origin.host)
        for (name, value) in origin.headers where name == "User-Agent" || sameSite {
            outgoing.setValue(value, forHTTPHeaderField: name)
        }
        return outgoing
    }

    /// Sends all of `file` from `start` on, asking the site for `size` bytes at a time. False, with
    /// nothing sent, if that isn't how the site answers: then it's to be asked in the ordinary way,
    /// which also knows what to make of a refusal, a playlist, or anything else unexpected.
    private static func sendInChunks(of size: Int, _ file: URL, from start: Int, to connection: NWConnection, files: ChunkedFiles,
                                     loader: SiteLoader, request: @Sendable (URL, String) async -> URLRequest?) async -> Bool {
        var position = start
        var total: Int?
        /// Sends the head before the first of the body; false once ffmpeg has hung up.
        func pass(_ data: Data, total length: Int, type: String?) async -> Bool {
            var data = data
            if total == nil {
                total = length
                data = head(status: 206, headers: [
                    "Content-Type": type ?? "application/octet-stream", "Accept-Ranges": "bytes",
                    "Content-Length": String(length - start), "Content-Range": "bytes \(start)-\(length - 1)/\(length)",
                ]) + data
            }
            return await send(data, on: connection)
        }
        while total.map({ position < $0 }) ?? true {
            if let kept = await files.piece(of: file, at: position) {
                guard await pass(kept.data.dropFirst(position - kept.start), total: kept.total, type: kept.type) else { return true }
                position = kept.end
                continue
            }
            if total != nil {
                await loader.leaveAGap(of: ChunkedFiles.gap)
            }
            let from = position
            let range = "bytes=\(from)-\(min(from + size, total ?? .max) - 1)"
            guard let (response, fetch) = await chunk(range, of: file, files: files, loader: loader, request: request) else {
                return total != nil // cut short: ffmpeg notices, and says so
            }
            defer { fetch.cancel() }
            guard let whole = ChunkedFiles.parse(contentRange: response.value(forHTTPHeaderField: "Content-Range")),
                  whole.start == from, total == nil || total == whole.total else { return total != nil }
            let id = loader.traffic.add(TVTraffic.Download(hold: { fetch.hold() }, release: { fetch.release() }))
            defer { loader.traffic.remove(id) }
            let type = response.value(forHTTPHeaderField: "Content-Type")
            var beginning = Data()
            var isListening = true
            var chunks = fetch.body.makeAsyncIterator()
            while isListening, let data = try? await chunks.next() {
                if from == 0, beginning.count < 2048 {
                    // A playlist passed on as it is would send ffmpeg past the proxy.
                    if total == nil, (beginning + data).count < min(2048, whole.total) {
                        beginning += data
                        continue
                    }
                    if total == nil {
                        guard ManifestRewriter.kind(contentType: type, url: file, start: beginning + data) == nil else { return false }
                        beginning += data
                        isListening = await pass(beginning, total: whole.total, type: type)
                        position += beginning.count
                        continue
                    }
                }
                if beginning.count < ChunkedFiles.keptBytes {
                    beginning += data
                }
                isListening = await pass(data, total: whole.total, type: type)
                position += data.count
            }
            await files.keep(.init(start: from, data: beginning, total: whole.total, type: type), of: file)
            guard isListening, position > from else { return total != nil }
        }
        return true
    }

    /// `range` of `file`, from wherever the site redirects to: each hop passes `request`'s checks.
    private static func chunk(_ range: String, of file: URL, files: ChunkedFiles, loader: SiteLoader,
                              request: @Sendable (URL, String) async -> URLRequest?) async -> (HTTPURLResponse, UpstreamFetch)? {
        let known = await files.address(of: file)
        // Where it was last time may have had enough of it: then from the beginning again.
        for first in known == file ? [file, file] : [known, file] {
            var address = first
            for _ in 0..<6 {
                guard let outgoing = await request(address, range),
                      let (response, fetch) = try? await UpstreamFetch.start(outgoing, redirects: .handBack, on: loader.session)
                else { break }
                if response.statusCode == 206 {
                    await files.found(file, at: address)
                    return (response, fetch)
                }
                fetch.cancel()
                guard (300..<400).contains(response.statusCode),
                      let next = response.value(forHTTPHeaderField: "Location").flatMap({ URL(string: $0, relativeTo: address)?.absoluteURL }),
                      ["http", "https"].contains(next.scheme?.lowercased())
                else { break }
                address = next
            }
            await files.found(file, at: nil)
        }
        return nil
    }

    /// The segments of a finished HLS playlist, in order, as `route` will name them when ffmpeg
    /// asks. Empty for a live playlist, and for one whose segments are parts of a larger file.
    static func segments(ofRewritten playlist: String, from upstream: URL, input: Int, route: ProxyRoute) -> [URL] {
        guard playlist.contains("#EXT-X-ENDLIST"), !playlist.contains("#EXT-X-BYTERANGE"),
              let base = route.proxied(upstream, input: input) else { return [] }
        return playlist.split(whereSeparator: \.isNewline).compactMap { line in
            guard !line.hasPrefix("#"),
                  let url = URL(string: line.trimmingCharacters(in: .whitespaces), relativeTo: base)?.absoluteURL,
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
            else { return nil }
            return route.upstream(for: parts.percentEncodedPath + (parts.percentEncodedQuery.map { "?\($0)" } ?? ""))?.url
        }
    }

    private static func handle(_ connection: NWConnection, route: ProxyRoute, origins: [Origin],
                               isLocal: @escaping @Sendable (String) -> Bool, loader: SiteLoader, files: ChunkedFiles,
                               refusals: OSAllocatedUnfairLock<Bool>, blocked: OSAllocatedUnfairLock<Bool>,
                               limiting: OSAllocatedUnfairLock<Bool>, pictures: OSAllocatedUnfairLock<Bool>) async {
        defer { connection.cancel() }
        guard let asked = await ProxyRequest.read(from: connection) else { return }
        guard asked.method == "GET", let (upstream, index) = route.upstream(for: asked.target),
              origins.indices.contains(index), upstream.host() != nil
        else {
            await respond(on: connection, status: 404)
            return
        }
        if let chunkSize = origins[index].chunkSize, let start = ChunkedFiles.start(ofRange: asked.range),
           await sendInChunks(of: chunkSize, upstream, from: start, to: connection, files: files, loader: loader,
                              request: { await request(for: $0, range: $1, origin: origins[index], isLocal: isLocal) }) {
            return
        }
        let key = SiteLoader.Key(url: upstream.absoluteString, input: index, range: asked.range)
        if let playlist = await loader.playlist(key) {
            await respond(on: connection, status: 200, headers: ["Content-Type": hlsType], body: playlist)
            return
        }

        // A segment comes from the loader, anything else straight from the site.
        let response: HTTPURLResponse
        var fetch: UpstreamFetch?
        defer { fetch?.cancel() }
        let next: () async -> Data?
        var isSegment = false
        if var segment = await loader.segment(key, at: upstream) {
            isSegment = true
            if await loader.sendsOnlyPictures {
                await respond(on: connection, status: 404)
                return
            }
            var head = await segment.response.head()
            // One fetched ahead may have failed for being early; ffmpeg would skip it for good.
            if segment.wasReadAhead, head?.statusCode != 429, !(200..<400).contains(head?.statusCode ?? 0),
               let again = await loader.segment(key, at: upstream, afresh: true) {
                segment = again
                head = await segment.response.head()
            }
            guard let head else {
                await respond(on: connection, status: 502)
                return
            }
            response = head
            let shared = segment.response
            var offset = 0
            next = {
                let bytes = await shared.bytes(after: offset)
                offset += bytes?.count ?? 0
                return bytes
            }
        } else {
            guard let outgoing = await request(for: upstream, range: asked.range, origin: origins[index], isLocal: isLocal),
                  let (head, started) = try? await UpstreamFetch.start(outgoing, redirects: .handBack, on: loader.session)
            else {
                await respond(on: connection, status: 502)
                return
            }
            response = head
            fetch = started
            var chunks = started.body.makeAsyncIterator()
            next = { try? await chunks.next() }
        }
        if [401, 403, 410].contains(response.statusCode) {
            refusals.withLock { $0 = true }
            await loader.forgetPlaylists()
        } else if response.statusCode == 429 {
            refusals.withLock { $0 = true }
            limiting.withLock { $0 = true }
        }

        if (300..<400).contains(response.statusCode) {
            // Back to ffmpeg, as an address on the proxy: the next hop is checked like the first.
            let location = response.value(forHTTPHeaderField: "Location")
                .flatMap { URL(string: $0, relativeTo: upstream)?.absoluteURL }
                .flatMap { route.proxied($0, input: index) }
            await respond(on: connection, status: response.statusCode,
                          headers: location.map { ["Location": $0.absoluteString] } ?? [:])
            return
        }

        var start = Data()
        while start.count < 2048, let chunk = await next() {
            start += chunk
        }
        if isSegment, start.count < 2048, SiteLoader.isPicture(start) {
            await loader.foundPicture()
            if await loader.sendsOnlyPictures {
                pictures.withLock { $0 = true }
            }
            await respond(on: connection, status: 404)
            return
        }
        let contentType = response.value(forHTTPHeaderField: "Content-Type")
        if (200..<300).contains(response.statusCode),
           let kind = ManifestRewriter.kind(contentType: contentType, url: upstream, start: start) {
            var body = start
            while let chunk = await next() {
                body += chunk
                guard body.count <= maximumManifest else {
                    await respond(on: connection, status: 502)
                    return
                }
            }
            switch ManifestRewriter.rewrite(String(decoding: body, as: UTF8.self), kind: kind, from: upstream,
                                            input: index, route: route) {
            case .rewritten(let rewritten):
                // Named for what it is, whatever the site called it.
                let type = kind == .hls ? hlsType : "application/dash+xml"
                if kind == .hls, response.statusCode == 200 || response.statusCode == 206 {
                    let segments = segments(ofRewritten: rewritten, from: upstream, input: index, route: route)
                    // A master playlist only names the others, so it's as good a minute later.
                    if !segments.isEmpty || rewritten.contains("#EXT-X-STREAM-INF") {
                        await loader.keep(Data(rewritten.utf8), for: key, segments: segments)
                    }
                }
                await respond(on: connection, status: response.statusCode, headers: ["Content-Type": type],
                              body: Data(rewritten.utf8))
            case .refused:
                // Couldn't be made safe for ffmpeg (an off-proxy address, a DTD, or unparseable):
                // don't hand it over.
                log.error("Refused an unsafe manifest")
                blocked.withLock { $0 = true }
                await respond(on: connection, status: 502)
            }
            return
        }

        // Anything else streams through, with what ffmpeg needs to seek in it.
        var headers: [String: String] = [:]
        for name in ["Content-Type", "Content-Length", "Content-Range", "Accept-Ranges"] {
            headers[name] = response.value(forHTTPHeaderField: name)
        }
        guard await send(head(status: response.statusCode, headers: headers) + start, on: connection) else { return }
        while let chunk = await next() {
            guard await send(chunk, on: connection) else { return } // ffmpeg hung up
        }
    }

    private static func head(status: Int, headers: [String: String]) -> Data {
        let lines = headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined()
        return Data("HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\n\(lines)Connection: close\r\n\r\n".utf8)
    }

    private static func respond(on connection: NWConnection, status: Int, headers: [String: String] = [:],
                                body: Data = Data()) async {
        var headers = headers
        headers["Content-Length"] = String(body.count)
        _ = await send(head(status: status, headers: headers) + body, on: connection)
    }

    private static func send(_ data: Data, on connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    /// Runs blocking work (name lookups) on a thread of its own.
    private static func offThePool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: work()) }
        }
    }
}

/// The request line and the Range header of what ffmpeg asked the proxy for.
struct ProxyRequest: Equatable {
    var method: String
    var target: String
    var range: String?

    init?(head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count == 3 else { return nil }
        method = String(parts[0])
        target = String(parts[1])
        range = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
            .map { $0.dropFirst("range:".count).trimmingCharacters(in: .whitespaces) }
    }

    /// Reads up to the end of the request's headers (at most 16 KB).
    static func read(from connection: NWConnection) async -> ProxyRequest? {
        var buffer = Data()
        while buffer.count < 16 * 1024 {
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                return ProxyRequest(head: String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            }
            let chunk: Data? = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, _, error in
                    continuation.resume(returning: error == nil ? data : nil)
                }
            }
            guard let chunk, !chunk.isEmpty else { return nil }
            buffer += chunk
        }
        return nil
    }
}

/// A session several fetches use, one after another over the same connections.
final class SharedSession: Sendable {
    /// nil once stopped: asking a session that has been invalidated for a task is a crash.
    private let session: OSAllocatedUnfairLock<URLSession?>

    init() {
        session = OSAllocatedUnfairLock(initialState: URLSession(configuration: UpstreamFetch.keepingNothing))
    }

    func task(with request: URLRequest, delegate: any URLSessionTaskDelegate) -> URLSessionDataTask? {
        session.withLock { session in
            let task = session?.dataTask(with: request)
            task?.delegate = delegate
            return task
        }
    }

    func stop() {
        session.withLock { session in
            session?.invalidateAndCancel()
            session = nil
        }
    }
}

/// One upstream request, its response as soon as the headers arrive and its body as it comes.
/// Redirects aren't followed here: they go back to ffmpeg through the proxy.
final class UpstreamFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let body: AsyncThrowingStream<Data, any Error>
    private let chunks: AsyncThrowingStream<Data, any Error>.Continuation
    private let waiting = OSAllocatedUnfairLock<CheckedContinuation<HTTPURLResponse, any Error>?>(initialState: nil)
    private let redirects: RedirectPolicy
    private let isHeld = OSAllocatedUnfairLock(initialState: false)

    /// What happens to a redirect. Every caller says which: the proxy's checks depend on it.
    enum RedirectPolicy {
        /// Answered with the redirect itself, for the proxy to hand back to ffmpeg rewritten, so
        /// the next hop passes the same checks as the first.
        case handBack
        /// Followed, but never from HTTPS to anything less (the yt-dlp updater: GitHub sends
        /// release files from another host).
        case followOverHTTPS
    }
    /// Set once in `begin`, before anything else can touch them.
    /// This fetch's own session, unless it's on a shared one.
    private var session: URLSession?
    private var task: URLSessionDataTask?

    /// `session`, when given, is shared: its connections stay open for the next request.
    static func start(_ request: URLRequest, redirects: RedirectPolicy,
                      on session: SharedSession? = nil) async throws -> (HTTPURLResponse, UpstreamFetch) {
        let fetch = UpstreamFetch(redirects: redirects)
        // Cancelling (a stop, a quit) ends the request, which answers the wait with an error.
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                fetch.waiting.withLock { $0 = continuation }
                fetch.begin(request, on: session)
            }
        } onCancel: {
            fetch.cancel()
        }
        return (response, fetch)
    }

    private init(redirects: RedirectPolicy) {
        var chunks: AsyncThrowingStream<Data, any Error>.Continuation?
        body = AsyncThrowingStream { chunks = $0 }
        self.chunks = chunks!
        self.redirects = redirects
        super.init()
    }

    private func begin(_ request: URLRequest, on shared: SharedSession?) {
        if let shared {
            guard let task = shared.task(with: request, delegate: self) else {
                answer(.failure(URLError(.cancelled)))
                chunks.finish(throwing: URLError(.cancelled))
                return
            }
            self.task = task
            task.resume()
            return
        }
        let session = URLSession(configuration: Self.keepingNothing, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        self.session = session
        self.task = task
        task.resume()
    }

    /// No cookie store, no cache.
    static var keepingNothing: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return configuration
    }

    func cancel() {
        if let session {
            session.invalidateAndCancel()
        } else {
            task?.cancel()
        }
    }

    /// Stops reading until `release`. Holding twice is holding once.
    func hold() {
        isHeld.withLock { isHeld in
            guard !isHeld else { return }
            isHeld = true
            task?.suspend()
        }
    }

    func release() {
        isHeld.withLock { isHeld in
            guard isHeld else { return }
            isHeld = false
            task?.resume()
        }
    }

    private func answer(_ result: Result<HTTPURLResponse, any Error>) {
        let continuation = waiting.withLock { waiting in
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        switch redirects {
        case .handBack:
            completionHandler(nil)
        case .followOverHTTPS:
            completionHandler(Self.isDowngrade(from: task.originalRequest?.url, to: request.url) ? nil : request)
        }
    }

    /// From HTTPS to anything less.
    static func isDowngrade(from original: URL?, to next: URL?) -> Bool {
        original?.scheme?.lowercased() == "https" && next?.scheme?.lowercased() != "https"
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else {
            answer(.failure(URLError(.badServerResponse)))
            completionHandler(.cancel)
            return
        }
        answer(.success(response))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        chunks.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if error == nil, let response = task.response as? HTTPURLResponse {
            answer(.success(response)) // a redirect not followed arrives without didReceive
        } else {
            answer(.failure(error ?? URLError(.badServerResponse)))
        }
        if let error {
            chunks.finish(throwing: error)
        } else {
            chunks.finish()
        }
        self.session?.finishTasksAndInvalidate()
    }
}
