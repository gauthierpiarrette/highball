import SwiftUI
import HighballKit

struct GameIcon: View {
    @Environment(AppState.self) private var state
    @Environment(\.displayScale) private var displayScale
    let game: LibraryItem
    let size: CGFloat

    var body: some View {
        let custom = state.coverStore.coverURL(for: game.id)
        GameArtwork(urls: [game.artworkTall, game.artworkWide], fallback: "gamecontroller",
                    iconURL: game.artworkIcon, minimumIconPixels: Int((size * displayScale).rounded(.up)),
                    localOverride: custom, coverVersion: state.coverVersion)
            .font(.system(size: size * 0.42))
            .frame(width: size, height: size)
            .clipShape(.rect(cornerRadius: size * 0.23))
            .overlay { RoundedRectangle(cornerRadius: size * 0.23).strokeBorder(.quaternary) }
            .accessibilityHidden(true)
    }
}

/// Artwork takes its parent's proposed size. Filling the frame never expands a tile's hit area.
struct GameArtwork: View {
    let urls: [URL?]
    let fallback: String
    var contentMode: ContentMode = .fill
    var iconURL: URL? = nil
    var minimumIconPixels = 0
    var localOverride: URL? = nil
    var coverVersion = 0
    @State private var loaded: (url: URL, image: NSImage)?

    var body: some View {
        Rectangle().fill(.quaternary.opacity(0.45))
            .overlay {
                if let loaded, loaded.url == iconURL || loaded.url == localOverride || urls.contains(loaded.url) {
                    Image(nsImage: loaded.image).resizable()
                        .aspectRatio(contentMode: loaded.url == iconURL ? .fit : contentMode)
                } else {
                    Image(systemName: fallback).foregroundStyle(.secondary)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .accessibilityHidden(true)
            .task(id: ArtworkRequest(urls: urls, icon: iconURL, minimumIconPixels: minimumIconPixels, localOverride: localOverride,
                                     version: localOverride == nil ? 0 : coverVersion)) {
                loaded = nil
                var smallIcon: (url: URL, image: NSImage)?
                if let iconURL, let icon = await CachedGalleryImageLoader.shared.image(at: iconURL) {
                    guard !Task.isCancelled else { return }
                    if icon.representations.contains(where: {
                        min($0.pixelsWide, $0.pixelsHigh) >= minimumIconPixels
                    }) {
                        loaded = (iconURL, icon)
                        return
                    }
                    smallIcon = (iconURL, icon)
                }
                guard !Task.isCancelled else { return }
                if let localOverride, let image = NSImage(contentsOf: localOverride) {
                    loaded = (localOverride, image)
                    return
                }
                for url in urls.compactMap({ $0 }) {
                    let image = await CachedGalleryImageLoader.shared.image(at: url)
                    guard !Task.isCancelled else { return }
                    if let image { loaded = (url, image); return }
                }
                loaded = smallIcon
            }
    }

    private struct ArtworkRequest: Equatable {
        let urls: [URL?]
        let icon: URL?
        let minimumIconPixels: Int
        let localOverride: URL?
        let version: Int
    }
}
