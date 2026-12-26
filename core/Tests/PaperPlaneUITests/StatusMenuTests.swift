import Testing
@testable import PaperPlaneUI

struct StatusMenuTests {
    static let always = ["Open Video…", "Play Copied Link", "Show Paper Plane", "-", "Settings…", "-",
                         "Quit Paper Plane"]

    // The menu bar icon: a click opens and closes the panel, and the menu is a right-click or
    // Control-click away, as in other menu bar apps.

    @Test func aClickTogglesThePanel() {
        #expect(MenuBarClick.action(rightButton: false, control: false) == .togglePanel)
    }

    @Test func aRightClickOrControlClickShowsTheMenu() {
        #expect(MenuBarClick.action(rightButton: true, control: false) == .showMenu)
        #expect(MenuBarClick.action(rightButton: false, control: true) == .showMenu)
        #expect(MenuBarClick.action(rightButton: true, control: true) == .showMenu)
    }

    @Test func withNothingPlayingItOffersToOpenSomething() {
        let items = StatusMenu.items(for: RemoteState())
        #expect(items.map(\.title) == Self.always)
        #expect(items.map(\.key) == ["o", "v", "1", "", ",", "", "q"])
        #expect(items[1].command == .playCopiedLink)
    }

    @Test func whatIsPlayingComesFirstWithItsTracks() {
        let state = RemoteState(
            phase: .playing, title: "Movie",
            audioChoices: [.init(id: "a1", name: "English (5.1)"), .init(id: "a2", name: "French (Stereo)")], audio: "a2",
            subtitleChoices: [.init(id: "s1", name: "English")], subtitle: nil)
        let items = StatusMenu.items(for: state)
        #expect(items.map(\.title) == ["Movie", "Pause", "Stop", "Audio", "Subtitles", "-"] + Self.always)
        #expect(items[0].command == nil && !items[0].isEnabled) // a heading
        #expect(items[3].submenu?.map(\.title) == ["English (5.1)", "French (Stereo)"])
        #expect(items[3].submenu?.map(\.isChecked) == [false, true])
        #expect(items[3].submenu?.first?.command == .selectAudio("a1"))
        #expect(items[4].submenu?.map(\.title) == ["Off", "English"])
        #expect(items[4].submenu?.map(\.isChecked) == [true, false])
        #expect(items[4].submenu?.first?.command == .selectSubtitle(nil))
    }

    @Test func oneAudioTrackNeedsNoMenuAndPreparingCantPlayYet() {
        let state = RemoteState(phase: .preparing, title: "Movie", audioChoices: [.init(id: "a1", name: "English")],
                                subtitleChoices: [.init(id: "s1", name: "English")])
        let items = StatusMenu.items(for: state)
        #expect(items.map(\.title) == ["Movie", "Play", "Stop", "-"] + Self.always)
        #expect(!items[1].isEnabled)

        var playing = state
        playing.phase = .playing
        #expect(StatusMenu.items(for: playing).map(\.title) == ["Movie", "Pause", "Stop", "Subtitles", "-"] + Self.always)
    }

    @Test func whatIsNextAndWhatWasPlayedAreInTheMenu() {
        let state = RemoteState(phase: .playing, title: "Movie", subtitleChoices: [.init(id: "s1", name: "English")], subtitle: "s1",
                                subtitleDelay: 0.5, upNext: [.init(title: "Next Movie"), .init(title: "Another")],
                                recents: [.init(id: "file:/a", title: "Old Movie", fraction: 0.5, note: "50 min left")])
        let items = StatusMenu.items(for: state)
        #expect(items.map(\.title).prefix(5) == ["Movie", "Pause", "Play Next: Next Movie", "Stop", "Subtitles"])
        #expect(items[2].command == .playNext)
        #expect(items[4].submenu?.map(\.title) == ["Off", "English", "-", "Show Earlier", "Show Later", "Reset Timing (0.5 s later)"])
        #expect(items[4].submenu?[4].command == .moveSubtitles(0.25))
        let recents = items.first { $0.title == "Recently Played" }?.submenu
        #expect(recents?.map(\.title) == ["Old Movie", "-", "Clear"])
        #expect(recents?.first?.command == .playRecent("file:/a"))
    }

    @Test func aFailureOffersToDismissIt() {
        let items = StatusMenu.items(for: RemoteState(phase: .failed("Broken."), title: "Movie"))
        #expect(items.map(\.title) == ["Movie", "Dismiss", "-"] + Self.always)
        #expect(items[1].command == .stop)
    }
}
