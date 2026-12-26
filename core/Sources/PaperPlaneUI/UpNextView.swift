import SwiftUI

/// What plays after this video, below the card: click one to play it now.
struct UpNextList: View {
    var state: RemoteState
    var actions: RemoteActions

    /// More than these scroll.
    static let rowsShown = 4

    var body: some View {
        ListSection(title: "Up Next") {
            if state.phase != .idle {
                Button(action: actions.playNext) {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(RemoteButtonStyle())
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .accessibilityLabel("Play Next")
                .help("Play the next video now (⌘→)")
            }
        } rows: {
            if state.upNext.count > Self.rowsShown {
                ScrollView {
                    rows
                }
                .frame(height: ListRow.height * (Double(Self.rowsShown) + 0.5)) // half a row says there's more
            } else {
                rows
            }
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(state.upNext) { waiting in
                ListRow(title: waiting.title, note: waiting.isNextEpisode ? "Next episode" : nil,
                        help: "Play “\(waiting.title)” now", play: { actions.playWaiting(waiting.id) }) {
                    if waiting.id != state.upNext.first?.id {
                        ListRow.button("chevron.up", "Move Up") { actions.moveWaiting(waiting.id, -1) }
                    }
                    ListRow.button("xmark", "Remove from Up Next") { actions.removeWaiting(waiting.id) }
                }
                .contextMenu {
                    Button("Play Now") { actions.playWaiting(waiting.id) }
                    if state.upNext.count > 1 {
                        Button("Move Up") { actions.moveWaiting(waiting.id, -1) }
                            .disabled(waiting.id == state.upNext.first?.id)
                        Button("Move Down") { actions.moveWaiting(waiting.id, 1) }
                            .disabled(waiting.id == state.upNext.last?.id)
                    }
                    Divider()
                    Button("Remove from Up Next") { actions.removeWaiting(waiting.id) }
                }
            }
        }
    }
}

/// What was watched before, below the drop zone: click one to go on from where it was left.
struct RecentsList: View {
    var recents: [RemoteState.Recent]
    var actions: RemoteActions

    var body: some View {
        ListSection(title: "Recently Played") {
            Button("Clear", action: actions.clearRecents)
                .buttonStyle(RemoteButtonStyle())
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("Forget everything you've played, and where you left it")
        } rows: {
            VStack(spacing: 0) {
                ForEach(recents) { recent in
                    ListRow(title: recent.title, note: recent.note, fraction: recent.fraction,
                            help: "Play “\(recent.title)”", play: { actions.playRecent(recent.id) }) {
                        ListRow.button("xmark", "Remove from Recently Played") { actions.removeRecent(recent.id) }
                    }
                }
            }
        }
    }
}

/// A heading with something at its end, and rows under it.
private struct ListSection<Trailing: View, Rows: View>: View {
    var title: String
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                trailing
            }
            .frame(height: 24)
            rows
        }
        .padding(.horizontal, 20) // the card's margins
        .padding(.bottom, 14)
    }
}

/// A video's title, which plays it, and small buttons after it.
private struct ListRow<Buttons: View>: View {
    var title: String
    var note: String?
    /// How much has been watched, drawn under the title.
    var fraction: Double?
    var help: String
    var play: () -> Void
    @ViewBuilder var buttons: Buttons
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 2) {
            Button(action: play) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle) // an episode's number is often near the end
                        Spacer(minLength: 0)
                        if let note {
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                    }
                    if let fraction {
                        GeometryReader { geometry in
                            Capsule().fill(.quaternary)
                            Capsule().fill(.tint).frame(width: geometry.size.width * fraction)
                        }
                        .frame(height: 2)
                        .accessibilityHidden(true)
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .buttonStyle(RemoteButtonStyle())
            .help(help)
            buttons
        }
        .padding(.horizontal, 8)
        .frame(height: ListRow<EmptyView>.height)
        .background(.quaternary.opacity(isHovered ? 0.6 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, -8) // the title in line with the heading
        .onHover { isHovered = $0 }
    }
}

extension ListRow where Buttons == EmptyView {
    static var height: Double { 34 }

    static func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(RemoteButtonStyle())
        .foregroundStyle(.secondary)
        .accessibilityLabel(label)
        .help(label)
    }
}

/// Shows the subtitles earlier or later, in quarter seconds, for a file made for another cut of
/// the film.
struct SubtitleTiming: View {
    nonisolated static let step = 0.25

    var delay: Double
    var set: (Double) -> Void
    var done: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("Subtitles")
            Text(TimeText.delay(delay))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer(minLength: 0)
            if delay != 0 {
                Button("Reset") { set(0) }
            }
            Button("Earlier") { set(delay - Self.step) }
                .buttonRepeatBehavior(.enabled)
                .help("Show the subtitles a quarter of a second earlier")
            Button("Later") { set(delay + Self.step) }
                .buttonRepeatBehavior(.enabled)
                .help("Show the subtitles a quarter of a second later")
            Button(action: done) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(RemoteButtonStyle())
            .foregroundStyle(.secondary)
            .accessibilityLabel("Hide subtitle timing")
            .help("Done")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
