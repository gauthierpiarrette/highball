import SwiftUI
import HighballKit

struct FeaturedGamesView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppState.self) private var state
    let games: [LibraryItem]
    @State private var rankedAppIDs: [Int] = []
    @State private var selectedID: String?
    @State private var paused = false
    @State private var forward = true
    @State private var visible = true

    private var slides: [LibraryItem] {
        let steamID: (LibraryItem) -> Int? = { game in
            game.steamAppID ?? game.gogSteamAppID ?? state.gameDB.entry(for: game)?.steam_appid
        }
        let eligible = games.filter { $0.source != .pin }
        let playable = eligible.filter { state.gameDB.entry(for: $0)?.isBlocked != true || $0.installedOnMac }
        let candidates = playable.isEmpty ? eligible : playable
        let bySteamID = Dictionary(candidates.compactMap { game in steamID(game).map { ($0, game) } },
                                   uniquingKeysWith: { first, second in first.installedAnywhere ? first : second })
        let ranked = rankedAppIDs.compactMap { bySteamID[$0] }
        let recent = LibraryIndex.installedForHome(candidates)
        var seen = Set<String>()
        var seenSteamIDs = Set<Int>()
        var slides: [LibraryItem] = []
        for game in ranked + recent + candidates {
            guard seen.insert(game.id).inserted else { continue }
            if let appID = steamID(game), !seenSteamIDs.insert(appID).inserted { continue }
            slides.append(game)
            if slides.count == 5 { break }
        }
        return slides
    }

    var body: some View {
        let slides = slides
        if !slides.isEmpty {
            let index = slides.firstIndex { $0.id == selectedID } ?? 0
            let game = slides[index]
            ZStack {
                FeaturedGameSlide(game: game, showsControls: slides.count > 1)
                    .id(game.id)
                    .transition(.asymmetric(insertion: .move(edge: forward ? .trailing : .leading),
                                            removal: .move(edge: forward ? .leading : .trailing)))
            }
            .frame(height: 260)
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 28).onEnded { drag in
                let delta = drag.translation
                if slides.count > 1, abs(delta.width) > abs(delta.height) * 1.5 {
                    step(delta.width < 0 ? 1 : -1, from: index, in: slides)
                }
            })
            .overlay(alignment: .bottomTrailing) {
                if slides.count > 1 {
                    HStack(spacing: 6) {
                        Button { paused.toggle() } label: {
                            Label(paused ? L("Resume slideshow") : L("Pause slideshow"),
                                  systemImage: paused ? "play.fill" : "pause.fill")
                        }
                        Button { step(-1, from: index, in: slides) } label: {
                            Label(L("Previous game"), systemImage: "chevron.left")
                        }
                        Button { step(1, from: index, in: slides) } label: {
                            Label(L("Next game"), systemImage: "chevron.right")
                        }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .environment(\.colorScheme, .dark)
                    .foregroundStyle(.white)
                    .padding(18)
                }
            }
            .clipShape(.rect(cornerRadius: 16))
            .onGeometryChange(for: Bool.self) { proxy in
                let frame = proxy.frame(in: .scrollView)
                guard let viewport = proxy.bounds(of: .scrollView) else { return true }
                return frame.intersects(CGRect(origin: .zero, size: viewport.size))
            } action: { visible = $0 }
            .task(id: Rotation(game: game.id, enabled: slides.count > 1 && !paused && visible && scenePhase == .active)) {
                guard slides.count > 1, !paused, visible, scenePhase == .active else { return }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard !Task.isCancelled else { return }
                let current = self.slides
                guard current.count > 1, let position = current.firstIndex(where: { $0.id == game.id }) else { return }
                step(1, from: position, in: current)
            }
            .task {
                let ranking = await SteamMostPlayed.shared.appIDs()
                guard !Task.isCancelled, !ranking.isEmpty else { return }
                let atStart = selectedID == nil
                rankedAppIDs = ranking
                if atStart { selectedID = self.slides.first?.id }
            }
        }
    }

    private func step(_ delta: Int, from index: Int, in slides: [LibraryItem]) {
        forward = delta > 0
        let next = (index + slides.count + delta) % slides.count
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.32)) { selectedID = slides[next].id }
    }

    private struct Rotation: Equatable {
        let game: String
        let enabled: Bool
    }
}

private struct FeaturedGameSlide: View {
    @Environment(AppState.self) private var state
    let game: LibraryItem
    let showsControls: Bool
    @State private var summary = ""

    var body: some View {
        GameArtwork(urls: [game.artworkHero, game.artworkWide, game.artworkTall], fallback: "gamecontroller")
            .overlay {
                LinearGradient(stops: [.init(color: .clear, location: 0.15), .init(color: .black.opacity(0.94), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(state.displayTitle(game)).font(.largeTitle.bold()).lineLimit(2)
                    if !summary.isEmpty {
                        Text(summary).font(.callout).lineLimit(2).frame(maxWidth: 450, alignment: .leading)
                    }
                    NavigationLink(value: game) {
                        Label(L("View game"), systemImage: "arrow.right")
                    }
                    .buttonStyle(.bordered)
                }
                .padding(22)
                .padding(.trailing, showsControls ? 110 : 0)
            }
            .environment(\.colorScheme, .dark)
            .foregroundStyle(.white)
            .task(id: game.steamAppID ?? game.gogSteamAppID) {
                guard let id = game.steamAppID ?? game.gogSteamAppID else { return }
                let language: SteamGameDetailsStore.Language = Locale.preferredLanguages.first?.hasPrefix("fr") == true ? .french : .english
                let details = await SteamGameDetailsStore.shared.details(appID: id, language: language)
                if !Task.isCancelled { summary = details?.summary ?? "" }
            }
    }
}

/// One public chart request per app session. The owned library is matched on the Mac.
private actor SteamMostPlayed {
    static let shared = SteamMostPlayed()
    private var request: Task<[Int], Never>?

    func appIDs() async -> [Int] {
        if let request { return await request.value }
        let request = Task {
            struct Chart: Decodable {
                struct Response: Decodable {
                    struct Rank: Decodable { let rank: Int; let appid: Int }
                    let ranks: [Rank]
                }
                let response: Response
            }
            let url = URL(string: "https://api.steampowered.com/ISteamChartsService/GetMostPlayedGames/v1/")!
            let request = URLRequest(url: url, timeoutInterval: 8)
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
                  data.count <= 256 * 1024, let chart = try? JSONDecoder().decode(Chart.self, from: data) else { return [Int]() }
            return chart.response.ranks.sorted { $0.rank < $1.rank }.map(\.appid)
        }
        self.request = request
        return await request.value
    }
}
