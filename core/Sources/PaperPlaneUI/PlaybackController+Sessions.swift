import AVFoundation
import Foundation
import PaperPlaneCore

/// Seeking anywhere in the movie, changing tracks, keeping the converted-video window and
/// following network changes: each either moves within the current session or starts a new one
/// (spec §4.2, §6).
extension PlaybackController {
    // MARK: - State for the UI

    /// What the remote window shows.
    public var remoteState: RemoteState {
        let remotePhase: RemoteState.Phase = switch phase {
        case .idle: .idle
        case .preparing: .preparing
        case .waitingForTV: .choosingTV(tvWentAway: tvWentAway)
        case .onTV: isPaused ? .paused : .playing
        case .failed(let message): .failed(message)
        }
        return RemoteState(
            phase: remotePhase, title: title ?? "", detail: detail, elapsed: movieTime, duration: duration,
            converted: convertedEnd, volume: volume, showsWelcome: showsWelcome, notice: notice,
            audioChoices: audioChoices, audio: audio?.id, subtitleChoices: subtitleChoices, subtitle: subtitle,
            loading: loading, canShowLog: failureLog != nil, showsTVHelp: showsTVHelp,
            // From the oldest segment still on disk, as seeking measures it.
            convertedFrom: stream.map { $0.session.offset + (segments.first?.start ?? 0) }, isLive: isLive,
            offersStartOver: offersStartOver, subtitleDelay: canMoveSubtitles ? subtitleDelay : nil,
            upNext: upNext.isEmpty ? nextEpisode.map { [.init(id: $0.id, title: $0.title, isNextEpisode: true)] } ?? []
                : upNext.map { .init(id: $0.id, title: $0.title) },
            // Only the empty window lists them, and the menu bar's menu.
            recents: history.entries.prefix(Self.recentsShown).map {
                .init(id: $0.id, title: $0.title, fraction: $0.fraction,
                      note: $0.isFinished ? "Watched" : TimeText.left($0.duration - $0.position))
            })
    }

    static let recentsShown = 4

    // MARK: - Seeking

    /// How many converted seconds ahead of the player are plenty for a web stream.
    static let comfortablyAhead = 60.0

    /// Moves by `seconds` (−10 or +10).
    public func skip(by seconds: Double) {
        seek(toMovieTime: movieTime + seconds)
    }

    /// Goes to `time` in the movie. Within what the current session has on disk this is a plain
    /// seek; anywhere else a new session starts there (spec §4.2). The TV seeks whether or not
    /// AirPlay reports it finished (docs/sony-test-results.md, row 7b), so there is nothing to
    /// wait for.
    public func seek(toMovieTime time: Double) {
        guard phase == .onTV, stream != nil, !isLive else { return }
        let target = playable(time)
        log.info("Seek to \(target), converted to \(self.convertedEnd ?? 0), listed to \(self.listedEnd ?? -1)")
        if let sessionTime = sessionTime(forMovieTime: target, listedEnd: listedEnd) {
            movieTime = target
            heading = (target, .now + .seconds(10))
            let abandoned = abandonSeek()
            proxy?.traffic.expectFetch()
            player.seek(to: CMTime(seconds: sessionTime, preferredTimescale: 600))
            if hasEnded { // it had stopped there
                hasEnded = false
                player.play()
            }
            if abandoned { // its session would have had these
                addLateSubtitles()
                applySubtitleDelay()
            }
        } else {
            restart(at: target, loading: "Moving to \(TimeText.clock(target))…")
        }
    }

    /// `time` within the film: from the start to a second short of the end, where conversion
    /// would find nothing.
    func playable(_ time: Double) -> Double {
        max(0, duration.map { min(time, max($0 - 1, 0)) } ?? time)
    }

    /// Where `time` is in the current session, if it can be played without a new session: from
    /// the oldest segment still on disk to a second short of what's converted (so the TV never
    /// waits on a segment ffmpeg is still writing), or to the end once conversion has finished; and
    /// no further than the TV knows about, `listedEnd`, or than it is while that isn't known.
    /// While a seek elsewhere loads it still plays, and can be gone back to.
    func sessionTime(forMovieTime time: Double, listedEnd: Double?) -> Double? {
        guard let stream, loading == nil || (seekTarget != nil && !changesTracks) else { return nil }
        let offset = stream.session.offset
        let earliest = offset + (segments.first?.start ?? 0)
        let converted = convertedEnd ?? offset
        let latest = conversionFinished ? converted : converted - 1
        guard time >= earliest, time <= latest, time <= listedEnd ?? movieTime else { return nil }
        return time - offset
    }

    /// How far the player, which over AirPlay is the TV, knows the film goes, or nil before it has
    /// looked. It reads the growing playlist again only every ten seconds or so, and a seek past
    /// what it has seen lands at the end of that instead.
    var listedEnd: Double? {
        guard let stream, let ranges = player.currentItem?.seekableTimeRanges else { return nil }
        let end = ranges.map(\.timeRangeValue.end.seconds).filter(\.isFinite).max()
        return end.map { stream.session.offset + $0 }
    }

    /// Gives up on a seek still starting its session: the user came back to where the old one
    /// plays, which goes on converting. False when there was none.
    private func abandonSeek() -> Bool {
        guard let abandoned = restarting, seekTarget != nil else { return false }
        abandoned.cancel()
        afterwards { await abandoned.value }
        restarting = nil
        loading = nil
        seekTarget = nil
        if !conversionPaused {
            stream?.session.resume()
        }
        return true
    }

    // MARK: - Tracks

    /// Switches the audio: a new session at the current time (spec §4.2).
    public func selectAudio(_ id: String) {
        guard stream != nil, let track = audioTracks.first(where: { $0.ref.id == id }), track.ref != audio else { return }
        audio = track.ref
        let name = audioChoices.first { $0.id == id }?.name ?? track.displayName // as the menus name it
        restart(at: nil, loading: "Switching to \(name)…")
    }

    /// Shows the subtitles with `SubtitleOption.id` `id`, or none. Text subtitles the session
    /// already offers switch on the spot; anything burned in, or not yet converted when the
    /// session started, takes a new session at the current time.
    public func selectSubtitle(_ id: String?) {
        guard let stream, id != subtitle else { return }
        let option = id.flatMap(subtitleOption)
        guard id == nil || option != nil else { return }
        subtitle = option?.id
        // Burned-in subtitles, and text the session doesn't offer yet, need a new session.
        let needsSession = option.map { burnsIn($0) || stream.subtitleNames[$0.id] == nil } ?? false
        if needsSession || stream.plan.burnIn != nil {
            restart(at: nil, loading: option == nil ? "Turning subtitles off…" : "Adding subtitles…")
        } else {
            applySubtitleSelection()
        }
    }

    func subtitleOption(_ id: String) -> SubtitleOption? {
        subtitleOptions.first { $0.id == id }
    }

    /// Pictures are always drawn into the video; text is with "Always draw subtitles into the
    /// picture", or once the player opens the media playlist, which has no subtitle tracks.
    func burnsIn(_ option: SubtitleOption) -> Bool {
        !option.isText || environment.settings().alwaysBurnInSubtitles || opensMediaPlaylist
    }

    /// Where the text subtitles are shown from their own timing can be changed: they're on, and
    /// aren't pictures.
    public var canMoveSubtitles: Bool {
        subtitle.flatMap(subtitleOption)?.isText == true
    }

    /// Shows the text subtitles `seconds` later than now, or earlier when negative.
    public func moveSubtitles(by seconds: Double) {
        setSubtitleDelay(subtitleDelay + seconds)
    }

    /// Shows the text subtitles `delay` seconds later than their file says. The TV has the ones it
    /// was given, so this takes a new session, once the last of several changes has been made.
    public func setSubtitleDelay(_ delay: Double) {
        guard canMoveSubtitles else { return }
        subtitleDelay = min(max(delay, -Self.longestSubtitleDelay), Self.longestSubtitleDelay)
        movingSubtitles?.cancel()
        movingSubtitles = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, stream != nil, canMoveSubtitles else { return }
            applySubtitleDelay()
        }
    }

    static let longestSubtitleDelay = 60.0

    /// A session being started may have been asked for before the last change.
    private func applySubtitleDelay() {
        guard let stream, loading == nil, canMoveSubtitles, stream.subtitleDelay != subtitleDelay else { return }
        restart(at: nil, loading: "Moving the subtitles…")
    }

    /// How long a video or a seek waits for its subtitles to be converted.
    private static let waitsForSubtitles = Duration.seconds(1)

    /// Converting the subtitles means reading the whole file, which takes minutes for a long film
    /// on a slow disk. Rather than keep it waiting, the video starts without, and they're added here.
    func addLateSubtitles() {
        guard let stream, loading == nil, subtitlesAreRead, let option = subtitle.flatMap(subtitleOption), option.isText,
              stream.plan.burnIn == nil, stream.subtitleNames[option.id] == nil, lateSubtitles != option.id
        else { return }
        lateSubtitles = option.id // once: a session that can't offer them won't the next time either
        if subtitleFiles?.files[option.id] == nil {
            turnOff(unreadable: option)
        } else {
            restart(at: nil, loading: "Adding subtitles…")
        }
    }

    private func turnOff(unreadable option: SubtitleOption) {
        subtitle = nil
        show(notice: "Paper Plane couldn't read the subtitles “\(option.displayName)”.")
    }

    /// What a session should show: the chosen audio, and the chosen subtitles, waiting for them
    /// to be converted if need be: as long as it takes when they're what it's for, as the old
    /// session plays on, but not long for a seek (`addLateSubtitles`). It starts at `start`, or, for a track change, wherever
    /// playback has got to by then. Text subtitles that couldn't be converted are turned off,
    /// with a notice, rather than stopping the video. Throws if the playback or session it was
    /// for has been replaced meanwhile.
    func request(at start: Double?) async throws -> StreamRequest {
        var option = subtitle.flatMap(subtitleOption)
        if option?.isText == true, !subtitlesAreRead, let extracting {
            if start == nil {
                let files = await extracting.value
                try Task.checkCancellation()
                subtitleFiles = files
                subtitlesAreRead = true
            } else {
                let deadline = ContinuousClock.now + Self.waitsForSubtitles
                while !subtitlesAreRead, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
        }
        if let chosen = option, chosen.isText, subtitleFiles?.files[chosen.id] == nil {
            option = nil
            if subtitlesAreRead || extracting == nil {
                turnOff(unreadable: chosen)
            }
        }
        // A live stream has nowhere else to start than its live edge. A film may have played to its
        // end by now, where there's nothing left to convert.
        return StreamRequest(start: isLive ? 0 : playable(start ?? movieTime), audio: audio, burnIn: option.flatMap { burnsIn($0) ? $0 : nil },
                             subtitles: subtitleFiles, subtitleDelay: subtitleDelay)
    }

    /// Selects the chosen subtitles among the current item's options, matched by their name in
    /// the master playlist (AVFoundation names options by language, so the NAME is the title).
    /// The choice is read once the options have loaded, so quick changes end on the last one.
    func applySubtitleSelection() {
        guard let item = player.currentItem else { return }
        Task { [weak self] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
            var titled: [(title: String, option: AVMediaSelectionOption)] = []
            for option in group.options {
                let titles = AVMetadataItem.metadataItems(from: option.commonMetadata,
                                                          filteredByIdentifier: .commonIdentifierTitle)
                if let title = try? await titles.first?.load(.stringValue) {
                    titled.append((title, option))
                }
            }
            guard let self, self.player.currentItem === item, let stream = self.stream else { return }
            let name = stream.plan.burnIn == nil ? self.subtitle.flatMap { stream.subtitleNames[$0] } : nil
            item.select(titled.first { $0.title == name }?.option, in: group) // nil turns subtitles off
        }
    }

    // MARK: - New sessions

    /// How long the skips after the first wait for the next one.
    static let settling = Duration.milliseconds(180)

    /// Starts a new session with the current choices, replacing the playing one when it's ready:
    /// at movie time `time` for a seek, or for a track change (nil) wherever playback has got to
    /// by then. A newer seek or track change replaces this one.
    func restart(at time: Double?, loading text: String) {
        guard let media else { return }
        if let earlier = restarting {
            earlier.cancel()
            afterwards { await earlier.value }
        }
        // Another skip while one is loading is seldom the last: a moment's wait saves starting,
        // and stopping, a session for each.
        let settles = seekTarget != nil && time != nil
        loading = text
        seekTarget = time
        if time == nil {
            changesTracks = true
        }
        if !isLive {
            // The new session needs the site, or the Mac, to itself; the TV plays on from what's
            // converted.
            stream?.session.pause()
        }
        proxy?.traffic.isRelaxed = false
        proxy?.traffic.hasSpare = false
        if let time {
            movieTime = time
        }
        restarting = Task {
            do {
                if settles {
                    try await Task.sleep(for: Self.settling)
                }
                let pipeline = try self.pipeline()
                let request = try await self.request(at: time)
                let stream = try await environment.startStream(pipeline, media, request)
                guard !Task.isCancelled else {
                    await stream.stop()
                    return
                }
                let old = self.stream
                adopt(stream)
                afterwards { await old?.stop() }
                loading = nil
                seekTarget = nil
                restarting = nil
                if phase == .onTV {
                    if !userPaused {
                        player.play()
                    }
                    // In case the TV starts the new, still-growing playlist at its live edge. Don't
                    // wait: over AirPlay the completion reports false even when the TV seeks.
                    seekToStart(of: stream.session)
                }
                // The address may have changed while this session started on the old one, and so may
                // the subtitles.
                networkChanged()
                addLateSubtitles()
                applySubtitleDelay()
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                log.error("Couldn't start a new session: \(String(describing: error), privacy: .private)")
                fail(PlaybackError.message(for: error, origin: origin), error: error)
            }
        }
    }

    /// Has the TV play `session` from where it was asked for, which a little of the video may come
    /// before, whatever the TV makes of the playlist's own word on that.
    func seekToStart(of session: TranscodeSession) {
        heading = (session.offset + session.startPosition, .now + .seconds(10))
        player.seek(to: CMTime(seconds: session.startPosition, preferredTimescale: 600)) { _ in }
    }

    /// The Mac's network changed. If its address moved, the TV can no longer reach the stream,
    /// so serve it again from the new address at the current time (spec §6). While a new
    /// session is starting this waits: that session checks again once it's ready.
    public func networkChanged() {
        guard let stream, loading == nil, let host = environment.host(),
              host != stream.server.baseURL.host()
        else { return }
        restart(at: nil, loading: "Reconnecting…")
    }

    // MARK: - The converted-video window

    /// Keeps converting ahead of the player, rests ffmpeg when it's far enough ahead, and deletes
    /// what the player has left behind (spec §4.2). With little disk space, keeps less ahead and
    /// says so once. A web stream's conversion is never rested (addendum M3-16).
    func manageWindow() {
        // During a seek the old session still plays on the TV: its segments aren't behind.
        // Nor does it convert any more, for that or for a track change.
        guard let stream, loading == nil else { return }
        // Far enough ahead that the download can leave the Wi-Fi to the TV.
        let ahead = (convertedEnd ?? stream.session.offset) - movieTime
        proxy?.traffic.isRelaxed = !isLive && ahead > Self.comfortablyAhead
        proxy?.traffic.hasSpare = !isLive && ahead > TranscodeSession.enoughAhead
        let window = SegmentWindow.forFreeSpace(freeSpace())
        let actions = window.actions(playhead: movieTime - stream.session.offset, segments: segments,
                                     conversionPaused: conversionPaused, conversionFinished: conversionFinished,
                                     restsConversion: !isWeb)
        for action in actions {
            switch action {
            case .pauseConversion:
                stream.session.pause()
                conversionPaused = true
            case .resumeConversion:
                stream.session.resume()
                conversionPaused = false
            case .delete(let old):
                stream.session.delete(old)
                segments.removeFirst(old.count)
            }
        }
        if window != SegmentWindow(), !warnedAboutSpace { // low enough to keep less ahead
            warnedAboutSpace = true
            show(notice: isWeb ? "Your Mac is low on disk space, so a long video may stop part-way through."
                : "Your Mac is low on disk space, so Paper Plane converts only a few minutes ahead.")
        }
    }

    /// Free space, asked for at most every 10 seconds: the query takes milliseconds of the main
    /// thread, and the window is checked on every tick and segment.
    private func freeSpace() -> Int64 {
        let now = ContinuousClock.now
        if let checked = freeSpaceChecked, now - checked.at < .seconds(10) {
            return checked.bytes
        }
        let bytes = environment.freeSpace() ?? .max
        freeSpaceChecked = (now, bytes)
        return bytes
    }
}
