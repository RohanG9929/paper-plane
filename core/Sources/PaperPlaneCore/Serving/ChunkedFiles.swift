import Foundation

/// Files from a site that slows down long requests (`ResolvedInput.Input.chunkSize`): YouTube sends
/// a whole file at about twice the speed it plays, and 10 MB of it twenty times as fast. The slow
/// download also kept the Wi-Fi busy all the while the TV was fetching.
///
/// So each file is asked for in chunks. What's known about it is kept: where the site redirected to,
/// and the beginning of what was last asked for, as starting a video or moving in it runs ffprobe
/// and ffmpeg over the same few places one after another.
actor ChunkedFiles {
    /// Part of a file, and the length and type of the whole.
    struct Piece: Sendable {
        var start: Int
        var data: Data
        var total: Int
        var type: String?
        var end: Int { start + data.count }
    }

    /// How much is kept from each place a file was asked for from, and how many of those.
    static let keptBytes = 1 << 20
    static let keptPieces = 24
    /// Between chunks once there's plenty converted, leaving the Wi-Fi to the TV.
    static let gap = Duration.seconds(4)

    private var pieces: [(url: URL, piece: Piece)] = [] // the last used last
    private var moved: [URL: URL] = [:]

    /// The longest kept piece of `url` that has something from `position` on.
    func piece(of url: URL, at position: Int) -> Piece? {
        let known = pieces.indices.filter {
            pieces[$0].url == url && pieces[$0].piece.start <= position && position < pieces[$0].piece.end
        }
        guard let index = known.max(by: { pieces[$0].piece.end < pieces[$1].piece.end }) else { return nil }
        let found = pieces.remove(at: index)
        pieces.append(found)
        return found.piece
    }

    func keep(_ piece: Piece, of url: URL) {
        guard !piece.data.isEmpty else { return }
        pieces.removeAll { $0.url == url && $0.piece.start >= piece.start && $0.piece.end <= piece.end }
        pieces.append((url, piece))
        if pieces.count > Self.keptPieces {
            pieces.removeFirst()
        }
    }

    /// Where `url` was last found.
    func address(of url: URL) -> URL {
        moved[url] ?? url
    }

    func found(_ url: URL, at address: URL?) {
        moved[url] = address == url ? nil : address
    }

    /// The first byte asked for by a `Range` header that wants all the rest, or by none; nil for
    /// any other.
    static func start(ofRange range: String?) -> Int? {
        guard let range else { return 0 }
        guard range.hasPrefix("bytes="), range.hasSuffix("-") else { return nil }
        return Int(range.dropFirst("bytes=".count).dropLast())
    }

    /// Where a `Content-Range` ("bytes 0-99/1000") begins, and the length of the whole file.
    static func parse(contentRange: String?) -> (start: Int, total: Int)? {
        guard let match = contentRange?.wholeMatch(of: /bytes (\d+)-\d+\/(\d+)/), let start = Int(match.1), let total = Int(match.2)
        else { return nil }
        return (start, total)
    }
}
