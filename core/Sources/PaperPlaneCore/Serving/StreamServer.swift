import Foundation
import Network
import os

/// Serves one session folder over HTTP, so the TV can fetch the stream itself
/// (docs/sony-test-results.md, row 0). Each server listens on a random port and a random
/// 128-bit token path: `http://<host>:<port>/<token>/master.m3u8`.
public final class StreamServer: Sendable {
    /// `http://<host>:<port>/<token>/`
    public let baseURL: URL
    private let listener: NWListener
    private let connections: Connections

    private init(baseURL: URL, listener: NWListener, connections: Connections) {
        self.baseURL = baseURL
        self.listener = listener
        self.connections = connections
    }

    /// Starts serving `folder` on `host`, an IPv4 address: the Mac's LAN address
    /// (`LANAddress.current()`) for the TV, or `127.0.0.1` in tests. `traffic` is told about
    /// each fetch, so a download from the web can make way for it.
    public static func start(serving folder: URL, on host: String, traffic: TVTraffic? = nil) async throws -> StreamServer {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true // notices a TV that was switched off
        tcp.keepaliveIdle = 30
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any)
        // The video goes ahead of everything else on the Wi-Fi. A download on the same network, this
        // Mac's own included, otherwise loses the TV so many packets that it never starts.
        parameters.serviceClass = .interactiveVideo
        let listener = try NWListener(using: parameters)
        let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        let responder = FileResponder(folder: folder, token: token)
        let connections = Connections()
        let queue = DispatchQueue(label: "dev.paperplane.stream-server")
        listener.newConnectionHandler = { connection in
            guard connections.add(connection) else {
                connection.cancel()
                return
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .failed: connection.cancel()
                case .cancelled: connections.remove(connection)
                default: break
                }
            }
            connection.start(queue: queue)
            receiveHead(on: connection, of: connections, responder: responder, traffic: traffic, buffer: Data())
        }

        // .waiting means the address isn't available (say, the Mac's IP just changed): it throws.
        try await listener.startAndWaitUntilReady(queue: queue)
        guard let port = listener.port else {
            listener.cancel()
            throw NWError.posix(.EADDRNOTAVAIL)
        }
        return StreamServer(baseURL: URL(string: "http://\(host):\(port.rawValue)/\(token)/")!, listener: listener,
                            connections: connections)
    }

    public func url(for file: String) -> URL {
        baseURL.appendingPathComponent(file)
    }

    /// Stops accepting connections and closes the idle ones. Requests already being answered finish.
    public func stop() {
        listener.cancel()
        connections.close()
    }

    /// The open connections, and which of them are being answered.
    private final class Connections: Sendable {
        private struct State {
            var open: [ObjectIdentifier: NWConnection] = [:]
            var answering: Set<ObjectIdentifier> = []
            var isClosed = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        /// False once the server has stopped.
        func add(_ connection: NWConnection) -> Bool {
            state.withLock { state in
                guard !state.isClosed else { return false }
                state.open[ObjectIdentifier(connection)] = connection
                return true
            }
        }

        func remove(_ connection: NWConnection) {
            state.withLock { state in
                state.open[ObjectIdentifier(connection)] = nil
                state.answering.remove(ObjectIdentifier(connection))
            }
        }

        func beganAnswering(_ connection: NWConnection) {
            state.withLock { _ = $0.answering.insert(ObjectIdentifier(connection)) }
        }

        /// Whether to wait for another request on `connection`.
        func finishedAnswering(_ connection: NWConnection) -> Bool {
            state.withLock { state in
                state.answering.remove(ObjectIdentifier(connection))
                return !state.isClosed
            }
        }

        func close() {
            let idle = state.withLock { state in
                state.isClosed = true
                return state.open.filter { !state.answering.contains($0.key) }.map(\.value)
            }
            idle.forEach { $0.cancel() }
        }
    }

    /// Reads up to the end of the request headers (at most 16 KB), answers, and waits for the next
    /// request: opening a connection is the slowest and least sure part of a fetch over busy Wi-Fi,
    /// so the TV gets to keep the ones it has.
    private static func receiveHead(on connection: NWConnection, of connections: Connections, responder: FileResponder,
                                    traffic: TVTraffic?, buffer: Data) {
        if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
            connections.beganAnswering(connection)
            traffic?.fetchBegan()
            let response = responder.response(to: String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            let rest = Data(buffer[end.upperBound...])
            connection.send(content: response.head, completion: .idempotent)
            connection.send(content: response.body, completion: .contentProcessed { error in
                traffic?.fetchEnded()
                guard connections.finishedAnswering(connection), response.keepsConnection, error == nil else {
                    // Everything sent still arrives before the close.
                    connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
                receiveHead(on: connection, of: connections, responder: responder, traffic: traffic, buffer: rest)
            })
            return
        }
        guard buffer.count <= 16 * 1024 else {
            connection.cancel()
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, isComplete, error in
            guard let data, !data.isEmpty else {
                if error != nil || isComplete {
                    connection.cancel()
                }
                return
            }
            receiveHead(on: connection, of: connections, responder: responder, traffic: traffic, buffer: buffer + data)
        }
    }
}
