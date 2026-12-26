import SwiftUI
import UniformTypeIdentifiers

/// Where videos dragged over the remote would go.
enum DropPlace: Equatable {
    case now, upNext
}

/// Takes files and links dropped on the remote. A delegate rather than `.dropDestination`, which
/// doesn't say where a drag is until it's dropped.
struct VideoDrop: DropDelegate {
    static let types = [UTType.fileURL, .url]

    var place: (CGPoint) -> DropPlace
    @Binding var target: DropPlace?
    var drop: @MainActor ([URL], DropPlace) -> Void

    func dropEntered(info: DropInfo) {
        target = place(info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let place = place(info.location)
        if target != place {
            target = place
        }
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) {
        target = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        let providers = info.itemProviders(for: Self.types)
        let place = place(info.location)
        target = nil
        guard !providers.isEmpty else { return false }
        Task { @MainActor in
            let urls = await Self.urls(from: providers)
            if !urls.isEmpty {
                drop(urls, place)
            }
        }
        return true
    }

    /// What was dropped, in order.
    @MainActor static func urls(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            let url = await withCheckedContinuation { (done: CheckedContinuation<URL?, Never>) in
                _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
            }
            if let url {
                urls.append(url)
            }
        }
        return urls
    }
}

/// Over the remote while a video is dragged to it and another is open: play it, or let it wait.
struct DropChoice: View {
    var place: DropPlace

    var body: some View {
        VStack(spacing: 8) {
            half("play.fill", "Play Now", isTarget: place == .now)
            half("text.line.last.and.arrowtriangle.forward", "Add to Up Next", isTarget: place == .upNext)
        }
        .padding(12)
        .background(.regularMaterial)
        .accessibilityHidden(true) // dragging is by sight; Open Video… does the same
    }

    private func half(_ symbol: String, _ title: String, isTarget: Bool) -> some View {
        Label(title, systemImage: symbol)
            .font(.title3.weight(.semibold))
            .foregroundStyle(isTarget ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isTarget ? AnyShapeStyle(.tint.opacity(0.14)) : AnyShapeStyle(.clear))
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: isTarget ? [] : [6, 5]))
                    .foregroundStyle(isTarget ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
            }
    }
}
