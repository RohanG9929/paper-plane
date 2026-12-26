import Foundation

/// Everything the remote window shows, as plain values, so the views can be rendered and
/// tested without a player.
public struct RemoteState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Nothing is open.
        case idle
        /// Probing and converting the first segments.
        case preparing
        /// Ready, held until the user picks the TV. `tvWentAway` when it was playing before.
        case choosingTV(tvWentAway: Bool)
        case playing
        case paused
        /// A plain-language message.
        case failed(String)
    }

    /// One entry in the audio or subtitle picker.
    public struct Choice: Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    /// A video waiting its turn.
    public struct Waiting: Equatable, Sendable, Identifiable {
        public var id: UUID
        public var title: String
        /// The next episode in the folder, which plays without having been queued.
        public var isNextEpisode: Bool

        public init(id: UUID = UUID(), title: String, isNextEpisode: Bool = false) {
            self.id = id
            self.title = title
            self.isNextEpisode = isNextEpisode
        }
    }

    /// Something watched before.
    public struct Recent: Equatable, Sendable, Identifiable {
        public var id: String
        public var title: String
        /// How much of it has been watched, from 0 to 1.
        public var fraction: Double
        /// "23 min left", or "Watched".
        public var note: String

        public init(id: String, title: String, fraction: Double, note: String) {
            self.id = id
            self.title = title
            self.fraction = fraction
            self.note = note
        }
    }

    public var phase: Phase
    public var title: String
    /// Size, range and length, e.g. "4K · HDR10 · 1 h 52 min".
    public var detail: String
    /// Movie time, in seconds.
    public var elapsed: Double
    /// nil while unknown.
    public var duration: Double?
    /// How far the conversion has got, in movie time. Seeking further starts a new session.
    public var converted: Double?
    /// 0…1.
    public var volume: Double
    /// Shows the one-time explainer instead of the drop zone.
    public var showsWelcome: Bool
    /// A passing message over whatever is showing, e.g. "“song.mp3” isn't a video file."
    public var notice: String?
    public var audioChoices: [Choice]
    /// The chosen audio's id.
    public var audio: String?
    public var subtitleChoices: [Choice]
    /// The chosen subtitles' id; nil when off.
    public var subtitle: String?
    /// While a seek or track change starts a new session: "Moving to 1:02:03…".
    public var loading: String?
    /// A failure's details were saved, so the remote offers Show Log.
    public var canShowLog: Bool
    /// Explain how to choose the TV, until it has been done once (design audit, move 2).
    public var showsTVHelp: Bool
    /// Where the current session starts, in movie time: converted video runs from here to
    /// `converted`. nil or 0 when it starts at the beginning.
    public var convertedFrom: Double?
    /// A live web stream (spec §5.3): "Live" in place of the scrubber, and no skipping.
    public var isLive: Bool
    /// The notice says the video went on from where it was left, and offers the beginning.
    public var offersStartOver: Bool
    /// How much later than their file says the subtitles show, in seconds. nil when that can't be
    /// changed: they're off, or pictures.
    public var subtitleDelay: Double?
    /// What plays after this, in order.
    public var upNext: [Waiting]
    /// What was watched before, the last first.
    public var recents: [Recent]

    public init(phase: Phase = .idle, title: String = "", detail: String = "", elapsed: Double = 0,
                duration: Double? = nil, converted: Double? = nil, volume: Double = 1, showsWelcome: Bool = false,
                notice: String? = nil, audioChoices: [Choice] = [], audio: String? = nil,
                subtitleChoices: [Choice] = [], subtitle: String? = nil, loading: String? = nil,
                canShowLog: Bool = false, showsTVHelp: Bool = true, convertedFrom: Double? = nil, isLive: Bool = false,
                offersStartOver: Bool = false, subtitleDelay: Double? = nil, upNext: [Waiting] = [], recents: [Recent] = []) {
        self.offersStartOver = offersStartOver
        self.subtitleDelay = subtitleDelay
        self.upNext = upNext
        self.recents = recents
        self.isLive = isLive
        self.phase = phase
        self.title = title
        self.detail = detail
        self.elapsed = elapsed
        self.duration = duration
        self.converted = converted
        self.volume = volume
        self.showsWelcome = showsWelcome
        self.notice = notice
        self.audioChoices = audioChoices
        self.audio = audio
        self.subtitleChoices = subtitleChoices
        self.subtitle = subtitle
        self.loading = loading
        self.canShowLog = canShowLog
        self.showsTVHelp = showsTVHelp
        self.convertedFrom = convertedFrom
    }

    /// Play/pause, skip and seek only mean something once the TV is playing the video.
    public var canControlPlayback: Bool {
        phase == .playing || phase == .paused
    }

    /// Skips and the scrubber: not for a live stream.
    public var canSeek: Bool {
        canControlPlayback && !isLive
    }

    /// Volume only reaches anything once the TV is playing.
    public var canAdjustVolume: Bool {
        canControlPlayback
    }

    /// How far along the track a seek can go, from 0 to 1: anywhere in a film of known length
    /// (past what's converted, a new session starts there), nowhere in one of unknown length.
    public var seekableFraction: Double {
        (duration ?? 0) > 0 ? 1 : 0
    }

    /// Audio and subtitles can be changed once the video is loaded.
    public var canChooseTracks: Bool {
        switch phase {
        case .choosingTV, .playing, .paused: true
        case .idle, .preparing, .failed: false
        }
    }

    /// The remote's menu and the menu bar's offer audio when there's more than one track, and
    /// subtitles when there are any.
    public var showsAudioChoices: Bool {
        canChooseTracks && audioChoices.count > 1
    }

    public var showsSubtitleChoices: Bool {
        canChooseTracks && !subtitleChoices.isEmpty
    }

    /// Subtitles can be shown earlier or later than their file says.
    public var canMoveSubtitles: Bool {
        canChooseTracks && subtitleDelay != nil
    }

    /// Dropped videos can wait for the one that's open.
    public var canQueue: Bool {
        phase == .preparing || canChooseTracks
    }

    /// The name of the speech-bubble button: what its menu offers.
    public var tracksLabel: String {
        switch (showsAudioChoices, showsSubtitleChoices) {
        case (true, true): "Audio and Subtitles"
        case (true, false): "Audio"
        default: "Subtitles"
        }
    }

    /// A seek or track change is starting a new session.
    public var isLoading: Bool {
        loading != nil && canChooseTracks
    }

    /// "Ready up to 0:40" while the conversion is behind the end, so the lighter part of the
    /// track explains itself. Empty once everything is converted or when unknown.
    public var convertedNote: String {
        let from = convertedFrom ?? 0
        guard let converted, let duration, converted < duration || from > 0 else { return "" }
        if from > 0 {
            return "Ready from \(TimeText.clock(from)) to \(TimeText.clock(converted)); a jump elsewhere takes a moment"
        }
        return "Ready up to \(TimeText.clock(converted)); a jump further on takes a moment"
    }

    public var status: String {
        if let loading, isLoading {
            return loading
        }
        return switch phase {
        case .idle: ""
        case .preparing: "Getting your video ready…"
        case .choosingTV(let tvWentAway):
            tvWentAway ? "TV disconnected — choose it again to continue" : "Choose your TV to start"
        case .playing: "Playing on your TV"
        case .paused: "Paused"
        case .failed(let message): message
        }
    }

    public var playButtonLabel: String {
        phase == .playing ? "Pause" : "Play"
    }

    /// Where `time` sits along `duration`, from 0 to 1.
    public static func fraction(of time: Double, in duration: Double?) -> Double {
        guard let duration, duration > 0, time.isFinite else { return 0 }
        return min(max(time / duration, 0), 1)
    }
}

public enum TimeText {
    /// "On time", "1.5 s later", "0.25 s earlier".
    public static func delay(_ seconds: Double) -> String {
        guard abs(seconds) >= 0.005 else { return "On time" }
        let amount = abs(seconds).formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US")))
        return "\(amount) s \(seconds > 0 ? "later" : "earlier")"
    }

    /// "23 min left", "1 h 5 min left".
    public static func left(_ seconds: Double) -> String {
        let minutes = Int((max(seconds, 60) / 60).rounded())
        return minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min left" : "\(minutes) min left"
    }

    /// "0:07", "12:34", "1:02:03".
    public static func clock(_ seconds: Double) -> String {
        let (hours, minutes, secs) = parts(seconds)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }

    /// "−47:26": the time left, with a true minus sign.
    public static func remaining(elapsed: Double, duration: Double) -> String {
        "−" + clock(max(duration - elapsed, 0))
    }

    /// "1 hour 2 minutes 3 seconds", for VoiceOver.
    public static func spoken(_ seconds: Double) -> String {
        let (hours, minutes, secs) = parts(seconds)
        let words = [(hours, "hour"), (minutes, "minute"), (secs, "second")]
            .filter { $0.0 > 0 }
            .map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
        return words.isEmpty ? "0 seconds" : words.joined(separator: " ")
    }

    /// Whole hours, minutes and seconds; 0 for negative or non-finite times.
    private static func parts(_ seconds: Double) -> (hours: Int, minutes: Int, seconds: Int) {
        let total = seconds.isFinite ? max(Int(seconds.rounded(.down)), 0) : 0
        return (total / 3600, total / 60 % 60, total % 60)
    }
}

public enum MediaSummary {
    /// "4K · HDR10 · 1 h 52 min": the video's size, its HDR format if any, and its length.
    public static func text(width: Int? = nil, height: Int?, hdr: String?, duration: Double?) -> String {
        var parts: [String] = []
        if let height, height > 0 {
            switch lines(width: width ?? 0, height: height) {
            case 2160...: parts.append("4K")
            case let lines: parts.append("\(lines)p")
            }
        }
        if let hdr {
            parts.append(hdr)
        }
        if let duration, duration.isFinite, duration > 0 {
            let total = Int(duration.rounded())
            let (hours, minutes) = (total / 3600, total / 60 % 60)
            parts.append(hours > 0 ? "\(hours) h \(minutes) min" : minutes > 0 ? "\(minutes) min" : "\(total) s")
        }
        return parts.joined(separator: " · ")
    }

    /// The size people know a video by. A widescreen film has its black bars cut off, so 1920 × 818
    /// is still 1080p; an upright video goes by its shorter side.
    private static func lines(width: Int, height: Int) -> Int {
        let known = [2160, 1440, 1080, 720, 576, 480, 360, 240]
        let (long, short) = (max(width, height), min(width, height))
        guard width > 0, !known.contains(short) else { return width > 0 ? short : height }
        let full = Double(long) * 9 / 16
        return known.first { abs(full - Double($0)) <= Double($0) * 0.05 && $0 > short } ?? short
    }
}
