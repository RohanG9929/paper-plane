import Foundation
import Observation
import PaperPlaneCore
import SwiftUI

/// What the user chose in Settings, kept in UserDefaults: how videos follow one another, and the
/// overrides for TVs that differ from the Sony Paper Plane was tested on (spec §4.1).
@MainActor @Observable
public final class SettingsStore {
    enum Key {
        static let allowSurround = "allowSurround"
        static let convertHDRToSDR = "convertHDRToSDR"
        static let alwaysBurnInSubtitles = "alwaysBurnInSubtitles"
        static let playsNextEpisode = "playsNextEpisode"
        static let remembersPlayback = "remembersPlayback"
    }

    @ObservationIgnored private let defaults: UserDefaults

    public var allowSurround: Bool {
        didSet { defaults.set(allowSurround, forKey: Key.allowSurround) }
    }
    public var convertHDRToSDR: Bool {
        didSet { defaults.set(convertHDRToSDR, forKey: Key.convertHDRToSDR) }
    }
    public var alwaysBurnInSubtitles: Bool {
        didSet { defaults.set(alwaysBurnInSubtitles, forKey: Key.alwaysBurnInSubtitles) }
    }
    public var playsNextEpisode: Bool {
        didSet { defaults.set(playsNextEpisode, forKey: Key.playsNextEpisode) }
    }
    public var remembersPlayback: Bool {
        didSet {
            defaults.set(remembersPlayback, forKey: Key.remembersPlayback)
            if !remembersPlayback {
                forget()
            }
        }
    }
    /// Clears what's remembered, when it's turned off.
    @ObservationIgnored public var forget: @MainActor () -> Void = {}

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let settings = Self.settings(from: defaults)
        allowSurround = settings.profile.surround
        convertHDRToSDR = !settings.profile.hdr
        alwaysBurnInSubtitles = settings.alwaysBurnInSubtitles
        playsNextEpisode = settings.playsNextEpisode
        remembersPlayback = settings.remembersPlayback
    }

    /// The settings as playback uses them. Reads UserDefaults directly, so any thread may ask.
    public nonisolated static func settings(from defaults: UserDefaults) -> PlaybackSettings {
        PlaybackSettings(
            profile: OutputProfile(
                surround: defaults.object(forKey: Key.allowSurround) as? Bool ?? OutputProfile.default.surround,
                hdr: !(defaults.object(forKey: Key.convertHDRToSDR) as? Bool ?? !OutputProfile.default.hdr)),
            alwaysBurnInSubtitles: defaults.bool(forKey: Key.alwaysBurnInSubtitles),
            playsNextEpisode: defaults.object(forKey: Key.playsNextEpisode) as? Bool ?? true,
            remembersPlayback: defaults.object(forKey: Key.remembersPlayback) as? Bool ?? true)
    }
}

/// Settings: a few switches, each saying what it's for. Those for the TV apply from the next video
/// (sooner whenever a new session starts, but that isn't promised).
public struct SettingsView: View {
    @Bindable var store: SettingsStore

    public init(store: SettingsStore) {
        self.store = store
    }

    public var body: some View {
        Form {
            Section {
                setting("Play the next episode", isOn: $store.playsNextEpisode,
                        "When a video ends and nothing is waiting in Up Next, goes on to the next episode in its folder.")
                setting("Remember what you play", isOn: $store.remembersPlayback,
                        "Goes on from where you left off, and lists what you played recently. Kept only on this Mac, and never for videos sent from your browser. Turning this off clears the list.")
            }
            Section {
                setting("Allow surround sound", isOn: $store.allowSurround,
                        "Sends 5.1 surround sound when the video has it. Many TVs play only stereo over AirPlay.")
                setting("Convert HDR to SDR", isOn: $store.convertHDRToSDR,
                        "For TVs that show HDR video too dark or washed out: converts it to standard dynamic range. Your Mac does more work.")
                setting("Always draw subtitles into the picture", isOn: $store.alwaysBurnInSubtitles,
                        "For TVs that don't show subtitle tracks. Your Mac does more work.")
            } header: {
                Text("Your TV")
            } footer: {
                Text("These apply from the next video you play.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func setting(_ title: String, isOn: Binding<Bool>, _ detail: String) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
            Text(detail)
        }
    }
}
