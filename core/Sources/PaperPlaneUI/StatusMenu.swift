/// The menu bar icon's menu, as plain values the app turns into an NSMenu: what's playing and
/// its tracks first, then opening things, then Settings and Quit.
public enum StatusMenu {
    public struct Item: Equatable, Sendable {
        public enum Command: Equatable, Sendable {
            case togglePlay, stop, openVideo, playCopiedLink, showRemote, settings, quit
            case selectAudio(String)
            /// nil turns subtitles off.
            case selectSubtitle(String?)
            /// Seconds later than now; negative is earlier.
            case moveSubtitles(Double)
            case resetSubtitleTiming
            case playNext
            /// A `RemoteState.Recent.id`.
            case playRecent(String)
            case clearRecents
        }

        public var title: String
        /// nil for a heading or a separator.
        public var command: Command?
        /// The key used with ⌘, if any.
        public var key: String
        public var isEnabled: Bool
        public var isChecked: Bool
        public var submenu: [Item]?

        public init(_ title: String, _ command: Command? = nil, key: String = "", isEnabled: Bool = true,
                    isChecked: Bool = false, submenu: [Item]? = nil) {
            self.title = title
            self.command = command
            self.key = key
            self.isEnabled = isEnabled
            self.isChecked = isChecked
            self.submenu = submenu
        }

        public static let separator = Item("-")
        public var isSeparator: Bool { title == "-" && command == nil }
    }

    public static func items(for state: RemoteState) -> [Item] {
        var items: [Item] = []
        if state.phase != .idle, !state.title.isEmpty {
            items.append(Item(state.title, isEnabled: false))
            if case .failed = state.phase {
                items.append(Item("Dismiss", .stop))
            } else {
                items.append(Item(state.playButtonLabel, .togglePlay, isEnabled: state.canControlPlayback))
                if let next = state.upNext.first {
                    items.append(Item("Play Next: \(next.title)", .playNext))
                }
                items.append(Item("Stop", .stop, key: "."))
            }
            if state.showsAudioChoices {
                items.append(Item("Audio", submenu: state.audioChoices.map {
                    Item($0.name, .selectAudio($0.id), isChecked: $0.id == state.audio)
                }))
            }
            if state.showsSubtitleChoices {
                items.append(Item("Subtitles", submenu: [Item("Off", .selectSubtitle(nil), isChecked: state.subtitle == nil)]
                    + state.subtitleChoices.map {
                        Item($0.name, .selectSubtitle($0.id), isChecked: $0.id == state.subtitle)
                    } + timing(of: state)))
            }
            items.append(.separator)
        }
        items += [
            Item("Open Video…", .openVideo, key: "o"),
            Item("Play Copied Link", .playCopiedLink, key: "v"),
        ]
        if !state.recents.isEmpty {
            items.append(Item("Recently Played", submenu: state.recents.map { Item($0.title, .playRecent($0.id)) }
                + [.separator, Item("Clear", .clearRecents)]))
        }
        items += [            Item("Show Paper Plane", .showRemote, key: "1"),
            .separator,
            Item("Settings…", .settings, key: ","),
            .separator,
            Item("Quit Paper Plane", .quit, key: "q"),
        ]
        return items
    }

    /// Moving the subtitles, below their names, once they're on.
    private static func timing(of state: RemoteState) -> [Item] {
        guard state.canMoveSubtitles, let delay = state.subtitleDelay else { return [] }
        return [
            .separator,
            Item("Show Earlier", .moveSubtitles(-SubtitleTiming.step)),
            Item("Show Later", .moveSubtitles(SubtitleTiming.step)),
        ] + (delay == 0 ? [] : [Item("Reset Timing (\(TimeText.delay(delay)))", .resetSubtitleTiming)])
    }
}

/// What a click on the menu bar icon does: a click opens and closes the panel, and a right-click
/// or Control-click shows the menu, as in other menu bar apps.
public enum MenuBarClick: Equatable, Sendable {
    case togglePanel
    case showMenu

    public static func action(rightButton: Bool, control: Bool) -> MenuBarClick {
        rightButton || control ? .showMenu : .togglePanel
    }
}
