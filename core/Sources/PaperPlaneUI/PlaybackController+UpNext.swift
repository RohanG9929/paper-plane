import AVFoundation
import Foundation
import PaperPlaneCore

/// A video waiting its turn.
public struct QueueItem: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var source: VideoSource
    public var title: String

    public init(_ source: VideoSource, id: UUID = UUID()) {
        self.id = id
        self.source = source
        title = switch source {
        case .file(let url): ResolvedInput.file(url).title
        case .link(let url): Links.direct(url)?.title ?? Links.placeholderTitle(for: url)
        }
    }
}

/// How a video starts: decided from what's remembered about it, or, for an episode, from what was
/// chosen for the one before.
struct Opening: Equatable, Sendable {
    var start = 0.0
    /// It goes on from where it was left, which the remote says.
    var isResumed = false
    var audio: TrackRef?
    var subtitle: String?
    var subtitleDelay = 0.0
}

/// The languages chosen for one episode, looked for again in the next.
struct TrackPreference: Equatable, Sendable {
    var audioLanguage: String?
    var audioTitle: String?
    /// nil when subtitles were off.
    var subtitles: SubtitleOption?

    func audio(among tracks: [AudioTrack]) -> TrackRef? {
        guard let audioLanguage else { return nil }
        let spoken = tracks.filter { $0.language == audioLanguage }
        return (spoken.first { $0.title == audioTitle } ?? spoken.first)?.ref
    }

    func subtitle(among options: [SubtitleOption]) -> String? {
        guard let subtitles else { return nil }
        let written = options.filter { $0.language == subtitles.language && $0.isForced == subtitles.isForced }
        let kind = written.filter { $0.isText == subtitles.isText }
        return (kind.first { $0.title == subtitles.title } ?? kind.first ?? written.first)?.id
    }
}

/// The next video, got ready while the last minutes of this one play, so it starts at once.
struct PreparedVideo: Sendable {
    struct Ready: Sendable {
        var media: PlaybackMedia
        var opening: Opening
        var settings: PlaybackSettings
        /// nil for a page, which yt-dlp has only named the video of.
        var stream: ServedStream?
        var subtitleFiles: SubtitleFiles?

        func discard() async {
            await stream?.stop()
            subtitleFiles?.remove()
        }
    }

    var item: QueueItem
    var ready: Task<Ready?, Never>?
    var page: Task<ResolvedPage?, Never>?
}

/// Several videos in a row: a queue, and the next episode in the folder once it's empty.
extension PlaybackController {
    /// How long before the end of a video the next is got ready.
    static let preparesAhead = 90.0

    /// What plays when this video ends: the queue's first, or else the next episode.
    public var next: QueueItem? {
        upNext.first ?? nextEpisode
    }

    // MARK: - The queue

    /// Adds the videos and links among `urls` to the end of the queue, or plays them when nothing
    /// is open.
    public func addToUpNext(_ urls: [URL]) {
        let items = Self.items(in: urls)
        guard !items.isEmpty, isActive else {
            play(urls)
            return
        }
        upNext += items
        show(notice: items.count > 1 ? "\(items.count) videos added to Up Next."
            : upNext.count > 1 ? "“\(items[0].title)” added to Up Next." : "“\(items[0].title)” plays next.")
        nextChanged()
    }

    /// The videos among `urls`, in the order Finder shows names, or else the web links.
    static func items(in urls: [URL]) -> [QueueItem] {
        let videos = VideoFiles.videos(in: urls).sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        let links = urls.filter { !$0.isFileURL }.compactMap { Links.webLink(in: $0.absoluteString) }
        return videos.isEmpty ? links.map { QueueItem(.link($0)) } : videos.map { QueueItem(.file($0)) }
    }

    /// Goes on to the next video now.
    public func playNext() {
        guard let next else { return }
        playFromUpNext(next.id)
    }

    /// Plays one of the queue, or the next episode, now. The others stay.
    public func playFromUpNext(_ id: UUID) {
        guard let item = upNext.first(where: { $0.id == id }) ?? (nextEpisode?.id == id ? nextEpisode : nil) else { return }
        upNext.removeAll { $0.id == id }
        open(item, keeping: trackPreference(for: item))
    }

    public func removeFromUpNext(_ id: UUID) {
        upNext.removeAll { $0.id == id }
        if nextEpisode?.id == id {
            nextEpisode = nil
        }
        nextChanged()
    }

    /// Moves a video one place up (−1) or down (+1).
    public func moveInUpNext(_ id: UUID, by places: Int) {
        guard let from = upNext.firstIndex(where: { $0.id == id }), upNext.indices.contains(from + places) else { return }
        upNext.swapAt(from, from + places)
        nextChanged()
    }

    /// Plays something watched before, from where it was left.
    public func playRecent(_ id: String) {
        guard let entry = history.entries.first(where: { $0.id == id }) else { return }
        var item = QueueItem(entry.source)
        item.title = entry.title
        open(item, keeping: nil)
    }

    /// What was chosen for the playing episode, for another from the same folder.
    private func trackPreference(for item: QueueItem) -> TrackPreference? {
        guard case .file(let next) = item.source, case .file(let current) = source, media != nil,
              next.deletingLastPathComponent().standardizedFileURL == current.deletingLastPathComponent().standardizedFileURL
        else { return nil }
        let spoken = audioTracks.first { $0.ref == audio }
        return TrackPreference(audioLanguage: spoken?.language, audioTitle: spoken?.title,
                               subtitles: subtitle.flatMap(subtitleOption))
    }

    /// Looks for the episode after the playing file, away from the main thread: the folder may be
    /// on another computer.
    func findNextEpisode() {
        guard environment.settings().playsNextEpisode, case .file(let file) = source else { return }
        let find = environment.nextEpisode
        Task { [weak self] in
            guard let next = await find(file), let self, self.source == .file(file), self.isActive else { return }
            self.nextEpisode = QueueItem(.file(next))
        }
    }

    // MARK: - The end

    /// How long before its end a video is ended.
    static let endsEarly = 0.4

    /// Ends the video a moment before its end. A TV that has played one out closes its AirPlay
    /// session, and a video handed over just then never starts (docs/sony-test-results.md,
    /// "Resume, Up Next and speed", row R3). Held on its last moment, the TV takes the next one as
    /// it would in the middle of a film.
    func endIfDue() {
        guard ending == nil, phase == .onTV, !isPaused, !hasEnded, loading == nil, conversionFinished, let stream,
              let last = segments.last?.end
        else { return }
        let end = min(stream.session.offset + last, duration ?? .infinity)
        guard end - movieTime < 1.2 else { return }
        ending = Task {
            try? await Task.sleep(for: .seconds(max(end - movieTime - Self.endsEarly, 0)))
            guard !Task.isCancelled else { return }
            ending = nil
            // Unless it was paused, or moved elsewhere, meanwhile.
            guard self.stream === stream, phase == .onTV, !isPaused, loading == nil, end - movieTime < 1.2 else { return }
            player.pause()
            reachedEnd()
        }
    }

    /// The video has played to its end: what's next starts, if there's anything. The TV and its
    /// AirPlay route stay.
    func reachedEnd() {
        guard phase == .onTV, seekTarget == nil, loading == nil, !isLive, !hasEnded else { return }
        hasEnded = true
        // A video the site cut short hasn't been watched, and its next part would be a surprise.
        guard !stoppedPartWay else { return }
        remember(finished: true)
        playNext()
    }

    /// AVPlayer stops by itself at the end. Over AirPlay it might not say why, so a stop there that
    /// nobody asked for counts too.
    func stoppedByItself() {
        guard phase == .onTV, !userPaused else { return }
        if conversionFinished, let duration, duration - movieTime < 1.5 {
            reachedEnd()
        } else {
            ranDry()
        }
    }

    /// The player says it has played to the end, which over AirPlay may only be the end of what the
    /// TV knew of.
    func playedOut() {
        if conversionFinished || isLive {
            reachedEnd()
        } else {
            ranDry()
        }
    }

    /// A TV that has played all it knows of a video still on its way takes that for the end and
    /// stops, and playing on doesn't move it: a new session starts there, once it has enough.
    func ranDry() {
        guard phase == .onTV, !userPaused, !hasEnded, !stoppedPartWay, loading == nil,
              Self.hasRunOut(at: movieTime, listedEnd: listedEnd, duration: isLive ? nil : duration)
        else { return }
        log.info("The TV ran out at \(self.movieTime), converted to \(self.convertedEnd ?? 0)")
        restart(at: isLive ? nil : movieTime, loading: "Waiting for more of the video…")
    }

    /// Whether a TV stopped at `time` had played all it knew of, short of the video's own end.
    static func hasRunOut(at time: Double, listedEnd: Double?, duration: Double?) -> Bool {
        guard let listedEnd else { return false }
        return listedEnd - time < 2 && (duration ?? .infinity) - time > 1.5
    }

    // MARK: - Getting the next one ready

    /// What's next is no longer what's been got ready, or is and can be soon.
    func nextChanged() {
        if let prepared, prepared.item != next {
            discardPrepared()
        }
        prepareNextIfDue()
    }

    /// Near the end, once the Mac has nothing left to do for this video, gets the next one ready:
    /// a file up to its first segments, and a page as far as yt-dlp takes it.
    func prepareNextIfDue() {
        guard prepared == nil, phase == .onTV, conversionFinished, !stoppedPartWay, let next, let duration,
              duration - movieTime < Self.preparesAhead, let pipeline = try? pipeline(traffic: nil)
        else { return }
        let environment = environment
        switch next.source {
        case .link(let url):
            guard Links.direct(url) == nil else { return }
            let title = next.title
            prepared = PreparedVideo(item: next, page: Task {
                try? await environment.resolvePage(url, nil, title)
            })
        case .file(let url):
            let settings = environment.settings()
            let entry = history.entry(for: next.source)
            let preference = trackPreference(for: next)
            prepared = PreparedVideo(item: next, ready: Task {
                guard let media = try? await environment.probe(pipeline, .file(url)), !Task.isCancelled else { return nil }
                let opening = Self.opening(media, startAt: nil, entry: entry, preference: preference)
                var ready = PreparedVideo.Ready(media: media, opening: opening, settings: settings)
                if media.subtitles.contains(where: \.isText) {
                    ready.subtitleFiles = try? await environment.extractSubtitles(pipeline, media)
                }
                let option = opening.subtitle.flatMap { id in media.subtitles.first { $0.id == id } }
                let isMissing = option.map { $0.isText && ready.subtitleFiles?.files[$0.id] == nil } ?? false
                if !Task.isCancelled, !isMissing {
                    let burnIn = option.flatMap { !$0.isText || settings.alwaysBurnInSubtitles ? $0 : nil }
                    ready.stream = try? await environment.startStream(pipeline, media, StreamRequest(
                        start: opening.start, audio: opening.audio, burnIn: burnIn, subtitles: ready.subtitleFiles,
                        subtitleDelay: opening.subtitleDelay))
                    // The rest waits for its turn.
                    ready.stream?.session.pause()
                }
                guard !Task.isCancelled else {
                    await ready.discard()
                    return nil
                }
                return ready
            })
        }
    }

    func discardPrepared() {
        guard let prepared else { return }
        self.prepared = nil
        prepared.page?.cancel()
        guard let ready = prepared.ready else { return }
        ready.cancel()
        afterwards { await ready.value?.discard() }
    }

    /// Where `media` starts and with which tracks. `startAt` is a place asked for, such as a
    /// link's own.
    nonisolated static func opening(_ media: PlaybackMedia, startAt: Double?, entry: WatchHistory.Entry?,
                                    preference: TrackPreference?) -> Opening {
        // Subtitles are off unless the file marks a track as forced (spec §4, step 2).
        var opening = Opening(start: startAt ?? 0, subtitle: media.subtitles.first(where: \.isForced)?.id)
        if let entry {
            if startAt == nil, let position = entry.resumePosition(in: media.info.duration) {
                opening.start = position
                opening.isResumed = true
            }
            opening.audio = media.info.audio.first { $0.ref.id == entry.audio }?.ref
            if entry.subtitle == nil || media.subtitles.contains(where: { $0.id == entry.subtitle }) {
                opening.subtitle = entry.subtitle
            }
            opening.subtitleDelay = entry.subtitleDelay
        } else if let preference {
            opening.audio = preference.audio(among: media.info.audio)
            opening.subtitle = preference.subtitle(among: media.subtitles) ?? opening.subtitle
        }
        return opening
    }

    // MARK: - What's remembered

    /// Notes where the video is, for the next time it's opened.
    func remember(finished: Bool = false) {
        lastRemembered = .now
        guard hasPlayed, let source, let title, let duration, !isLive, environment.settings().remembersPlayback else { return }
        history.record(WatchHistory.Entry(
            source: source, title: title, position: finished ? 0 : movieTime, duration: duration,
            isFinished: finished || (hasEnded && !stoppedPartWay), audio: audio?.id, subtitle: subtitle,
            subtitleDelay: subtitleDelay))
    }

    /// From the beginning, after going on from where it was left.
    public func startOver() {
        dismissNotice()
        guard stream != nil else { return }
        if phase == .onTV {
            seek(toMovieTime: 0)
        } else {
            restart(at: 0, loading: "Going back to the start…")
        }
    }
}
