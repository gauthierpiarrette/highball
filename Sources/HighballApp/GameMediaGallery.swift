import SwiftUI
import HighballKit

struct GameMediaGallery: View {
    @Environment(AppState.self) private var state
    let item: LibraryItem
    let details: SteamGameDetails?
    let width: CGFloat
    @State private var selectedIndex: Int?
    @State private var openedPreviews: [Preview] = []
    @State private var dropTargeted = false

    private struct Preview {
        let label: String
        let thumbnail: [URL?]
        let full: [URL?]
        var local: URL? = nil
    }

    private var previews: [Preview] {
        let screenshots = details?.screenshots ?? []
        var media = screenshots.enumerated().map { index, image in
            Preview(label: String(format: L("Screenshot %d"), index + 1),
                    thumbnail: [image.thumbnail], full: [image.full])
        }
        let custom = state.coverStore.coverURL(for: item.id)
        let artwork = [item.artworkHero, details?.header, item.artworkWide, item.artworkTall]
        if (media.isEmpty || custom != nil), custom != nil || artwork.contains(where: { $0 != nil }) {
            media.append(Preview(label: L("Game artwork"), thumbnail: artwork, full: artwork, local: custom))
        }
        return media
    }

    var body: some View {
        let previews = previews
        if !previews.isEmpty {
            let cardWidth = previews.count == 1 ? min(width, 630) : min(width * 0.62, 900)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(previews.indices, id: \.self) { index in
                        let preview = previews[index]
                        Button {
                            openedPreviews = previews
                            selectedIndex = index
                        } label: {
                            GameArtwork(urls: preview.thumbnail, fallback: "photo",
                                        localOverride: preview.local, coverVersion: state.coverVersion)
                                .frame(width: cardWidth, height: cardWidth * 9 / 16)
                                .clipShape(.rect(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(preview.label)
                    }
                }
                .scrollTargetLayout()
                .padding(.bottom, 4)
            }
            .scrollTargetBehavior(.viewAligned)
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.image], isTargeted: $dropTargeted) { state.acceptCoverDrop($0, for: item) }
            .sheet(isPresented: Binding(get: { selectedIndex != nil }, set: { if !$0 { selectedIndex = nil } })) {
                if let selectedIndex, openedPreviews.indices.contains(selectedIndex) {
                    previewWindow(openedPreviews, index: selectedIndex)
                }
            }
        }
    }

    private func previewWindow(_ previews: [Preview], index: Int) -> some View {
        let preview = previews[index]
        let previewWidth = max(420, min(width, 900))
        return VStack(spacing: 12) {
            GameArtwork(urls: preview.full, fallback: "photo", contentMode: .fit,
                        localOverride: preview.local, coverVersion: state.coverVersion)
                .frame(width: previewWidth, height: previewWidth * 9 / 16)
                .clipShape(.rect(cornerRadius: 8))
                .id(index)
            HStack {
                Text(preview.label).foregroundStyle(.secondary)
                Spacer()
                if previews.count > 1 {
                    Button { selectedIndex = max(0, index - 1) } label: {
                        Label(L("Previous image"), systemImage: "chevron.left").labelStyle(.iconOnly)
                    }
                    .disabled(index == 0)
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    Button { selectedIndex = min(previews.count - 1, index + 1) } label: {
                        Label(L("Next image"), systemImage: "chevron.right").labelStyle(.iconOnly)
                    }
                    .disabled(index == previews.count - 1)
                    .keyboardShortcut(.rightArrow, modifiers: [])
                }
                Button(L("Done")) { selectedIndex = nil }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
    }
}
