import PitchsideDesign
import PitchsideModel
import SwiftUI

@main
struct PitchsideApp: App {
  @UIApplicationDelegateAdaptor(PitchsideDelegate.self) private var delegate
  @State private var model: AppModel

  init() {
    let store: GameStore
    var mirrored = false
    #if DEBUG
      // `-PitchsideDemo`: a separate folder filled with invented games, for screenshots.
      if ProcessInfo.processInfo.arguments.contains("-PitchsideFresh") {
        // `-PitchsideFresh`: an empty folder, as on a new install.
        store = Demo.freshStore()
      } else if ProcessInfo.processInfo.arguments.contains("-PitchsideDemo") {
        store = Demo.store(reopen: ProcessInfo.processInfo.arguments.contains("-PitchsideReopenDemo"))
      } else {
        if let standard = try? GameStore.standard() {
          store = standard
          mirrored = true
        } else {
          store = Demo.scratchStore()
        }
      }
    #else
      store = try! GameStore.standard()
      mirrored = true
    #endif
    var service: (any ThrowingWoodService)?
    #if DEBUG
      // Never production's api from a Debug build unless asked (`-PitchsideLiveAPI`).
      if !ProcessInfo.processInfo.arguments.contains("-PitchsideLiveAPI") { service = DemoThrowingWood() }
    #endif
    _model = State(initialValue: AppModel(store: store, mirrored: mirrored, throwingWood: service))
  }

  var body: some Scene {
    WindowGroup {
      RootView()
        .environment(model)
        .tint(Color.psText)
    }
  }
}

/// Only the live input surface requests landscape. A score sheet or timeline
/// opened directly starts with the same portrait policy as Games.
struct LivePitchVisible: PreferenceKey {
  static let defaultValue = false
  static func reduce(value: inout Bool, nextValue: () -> Bool) {
    value = value || nextValue()
  }
}

@MainActor
private final class PitchsideDelegate: NSObject, UIApplicationDelegate {
  private(set) static var orientations: UIInterfaceOrientationMask = .portrait

  func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?)
    -> UIInterfaceOrientationMask { Self.orientations }

  func application(
    _ application: UIApplication, configurationForConnecting session: UISceneSession,
    options: UIScene.ConnectionOptions
  ) -> UISceneConfiguration {
    let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
    configuration.delegateClass = PitchsideSceneDelegate.self
    return configuration
  }

  static func showLivePitch(_ live: Bool) {
    let requested: UIInterfaceOrientationMask = live ? .landscape : .portrait
    guard orientations != requested else { return }
    orientations = requested
    for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
      scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
      scene.requestGeometryUpdate(.iOS(interfaceOrientations: requested))
    }
  }
}

@MainActor
private final class PitchsideSceneDelegate: NSObject, UIWindowSceneDelegate {
  // Keep the scene callback visible to iOS 27 when building with the iOS 26 SDK.
  @objc(supportedInterfaceOrientationsForWindowScene:)
  func supportedInterfaceOrientations(for windowScene: UIWindowScene) -> UIInterfaceOrientationMask {
    PitchsideDelegate.orientations
  }
}

// MARK: - Root and the tab bar

enum AppSection: String, CaseIterable {
  case games = "Games"
  case roster = "Roster"
  case stats = "Stats"

  /// The tab's name in the anonymous counts (docs/ANALYTICS.md).
  var counted: CountedScreen {
    switch self {
    case .games: .games
    case .roster: .roster
    case .stats: .stats
    }
  }

  var symbol: String {
    switch self {
    case .games: "list.bullet.rectangle"
    case .roster: "person.2"
    case .stats: "chart.bar.xaxis"
    }
  }
}

/// Where a pushed screen goes.
enum Route: Hashable {
  case sheet(UUID)
  case stats(UUID)
  /// The reference games, and one of them opened from that list.
  case references
  case reference(UUID)
  /// The Throwing Wood section and the account (1.1.0).
  case throwingWood
  case account
  /// A Throwing Wood game's sheet, opened from that section (its back says so).
  case throwingWoodSheet(UUID)
}

/// Each section keeps its navigation and unfinished work when the scorer switches tabs.
struct RootView: View {
  @Environment(\.scenePhase) private var scenePhase
  @Environment(AppModel.self) private var model
  @State private var tab: AppSection = .games
  @State private var gamesPath: [Route] = []
  @State private var statsPath: [Route] = []
  @State private var newGame = false
  @State private var scoring: ScoringSession?
  @State private var resumeProblem: String?
  @State private var livePitchVisible = false
  @State private var fileTask: Task<Void, Never>?
  @State private var openingName: String?
  @State private var fileProblem: String?
  @State private var importedSheet: Game?

  private var showsLivePitch: Bool { livePitchVisible && importedSheet == nil }

  var body: some View {
    VStack(spacing: 0) {
      TabView(selection: $tab) {
        SwiftUI.Tab("Games", systemImage: AppSection.games.symbol, value: AppSection.games) {
          games.toolbarVisibility(.hidden, for: .tabBar)
        }
        SwiftUI.Tab("Roster", systemImage: AppSection.roster.symbol, value: AppSection.roster) {
          NavigationStack { RosterView() }.toolbarVisibility(.hidden, for: .tabBar)
        }
        SwiftUI.Tab("Stats", systemImage: AppSection.stats.symbol, value: AppSection.stats) {
          NavigationStack(path: $statsPath) {
            StatsTabView().navigationDestination(for: Route.self) { destination($0, back: "Stats") }
          }
          .toolbarVisibility(.hidden, for: .tabBar)
        }
      }
      if !livePitchVisible { TabBar(tab: $tab) }
    }
    .onOpenURL { url in
      guard FileLimits.acceptsHandoff(url) else { return }
      openFile(url, fromOutside: true)
    }
    .overlay(alignment: .bottom) {
      if let openingName {
        HStack(spacing: 12) {
          ProgressView().accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text("Opening").font(PSFont.body(16, .bold)).foregroundStyle(Color.psText)
            Text(openingName).font(PSFont.body(14)).foregroundStyle(Color.psMuted).lineLimit(1)
          }
          Spacer(minLength: 8)
          Button("Cancel") { fileTask?.cancel(); fileTask = nil; self.openingName = nil }
            .buttonStyle(.quiet).accessibilityHint("Stops opening this file")
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).psCard().padding(16)
        .accessibilityElement(children: .contain).accessibilityIdentifier("openingFile")
      }
    }
    .sheet(item: $importedSheet) { game in
      // A score arriving while scoring or setting up a game opens above that work.
      NavigationStack {
        ScoreSheetView(id: game.id, back: livePitchVisible ? "live game" : tab.rawValue)
          .navigationDestination(for: Route.self) { destination($0, back: "Score sheet") }
      }
    }
    .alert("Not opened", isPresented: .constant(fileProblem != nil), presenting: fileProblem) { _ in
      Button("OK") { fileProblem = nil }
    } message: { Text($0) }
    .onPreferenceChange(LivePitchVisible.self) { livePitchVisible = $0 }
    // anonymous counts of the tab shown and the live scorer (docs/ANALYTICS.md)
    .onChange(of: tab, initial: true) { _, tab in AppCounter.shared.count(.screen(tab.counted)) }
    .onChange(of: scoring != nil) { _, on in if on { AppCounter.shared.count(.screen(.scorer)) } }
    .onChange(of: showsLivePitch) { _, visible in
      if scenePhase == .active { PitchsideDelegate.showLivePitch(visible) }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        PitchsideDelegate.showLivePitch(showsLivePitch)
        model.syncFiles()
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: .NSUbiquityIdentityDidChange)) { _ in model.syncFiles() }
    .task { await model.throwingWood.check() }
    .background(Color.psGround)
    #if DEBUG
      .onAppear(perform: openForScreenshot)
    #endif
    .alert("Could not reopen the game", isPresented: .constant(resumeProblem != nil)) {
      Button("OK") { resumeProblem = nil }
    } message: { Text(resumeProblem ?? "") }
  }

  private func openFile(_ url: URL, fromOutside: Bool) {
    fileTask?.cancel()
    openingName = url.lastPathComponent
    fileProblem = nil
    fileTask = Task {
      do {
        let game = try await model.open(url: url)
        try Task.checkCancellation()
        if fromOutside {
          importedSheet = game
        } else {
          gamesPath.append(.sheet(game.id))
        }
      } catch {
        guard !Task.isCancelled else { return }
        fileProblem = AppModel.words(error)
      }
      guard !Task.isCancelled else { return }
      openingName = nil
      fileTask = nil
    }
  }

  @ViewBuilder private var games: some View {
    if let session = scoring {
      ScorerView(session: session) {
        model.refresh()
        if session.scorer.state.over {
          gamesPath = [.sheet(session.id)]
        }
        scoring = nil
      }.id(session.id)
    } else if newGame {
      NewGameFlow(cancelled: { newGame = false }) { scorer in
        newGame = false
        scoring = ScoringSession(scorer)
      }
    } else {
      NavigationStack(path: $gamesPath) {
        HomeView(newGame: { newGame = true }, carryOn: { game in
          do { scoring = try ScoringSession(model.scorer(for: game)) }
          catch { resumeProblem = String(describing: error) }
        }, openFile: { openFile($0, fromOutside: false) }, opening: openingName != nil)
        .navigationDestination(for: Route.self) { destination($0, back: "Score sheet") }
      }
    }
  }

  #if DEBUG
    /// `-PitchsideScreen <name>` opens one screen at launch (screenshots of the demo).
    func openForScreenshot() {
      let args = ProcessInfo.processInfo.arguments
      guard let i = args.firstIndex(of: "-PitchsideScreen"), i + 1 < args.count else { return }
      let game = model.finished.first { !$0.isImported }
      switch args[i + 1] {
      case "sheet": if let game { gamesPath = [.sheet(game.id)] }
      case "stats": if let game { gamesPath = [.sheet(game.id), .stats(game.id)] }
      case "imported": if let g = model.finished.first(where: \.isImported) { gamesPath = [.sheet(g.id)] }
      // The play by play of the demo's game with recorded spots (`-PitchsideStoreShot`
      // plays it to the end), else of the opened Throwing Wood file.
      case "replay":
        let spotted = model.finished.first { !$0.isImported && $0.capture.stand }
        if let g = spotted ?? model.finished.first(where: \.isImported) { gamesPath = [.sheet(g.id)] }
      case "references": gamesPath = [.references]
      case "throwingwood": gamesPath = [.throwingWood]
      case "account": gamesPath = [.throwingWood, .account]
      case "reference":
        if let i = args.firstIndex(of: "-PitchsideReference"), i + 1 < args.count,
          let entry = model.references.first(where: { $0.reference.file.contains(args[i + 1]) }) {
          gamesPath = [.references, .reference(entry.id)]
        } else if let entry = model.references.first {
          gamesPath = [.references, .reference(entry.id)]
        }
      case "roster": tab = .roster
      case "statstab": tab = .stats
      case "teams", "thisgame": newGame = true
      case "scorer": if let g = model.playing.first { scoring = try? ScoringSession(model.scorer(for: g)) }
      default: break
      }
    }
  #endif

  @ViewBuilder func destination(_ route: Route, back: String) -> some View {
    switch route {
    case .sheet(let id):
      ScoreSheetView(id: id) { session in
        tab = .games
        gamesPath = []
        scoring = session
      }
    case .stats(let id): GameStatsView(id: id, back: back)
    case .references: ReferenceGamesView()
    case .reference(let id): ScoreSheetView(id: id, back: "Reference games")
    case .throwingWood: ThrowingWoodView { gamesPath.append(.throwingWoodSheet($0)) }
    case .throwingWoodSheet(let id): ScoreSheetView(id: id, back: "Throwing Wood")
    case .account: AccountView()
    }
  }
}

/// The live game or finished timeline currently open in Games.
final class ScoringSession: Identifiable {
  let scorer: LiveScorer
  var id: UUID { scorer.game.id }
  let showTimeline: Bool
  let initialTurn: Int?
  init(_ scorer: LiveScorer, showTimeline: Bool = false, initialTurn: Int? = nil) {
    self.initialTurn = initialTurn
    self.scorer = scorer
    self.showTimeline = showTimeline
  }
}

/// A fixed section switcher with scalable labels and a full-width touch target per tab.
struct TabBar: View {
  @Binding var tab: AppSection

  var body: some View {
    HStack(spacing: 0) {
      ForEach(AppSection.allCases, id: \.self) { section in
        let selected = tab == section
        Button {
          tab = section
        } label: {
          VStack(spacing: 3) {
            Image(systemName: section.symbol)
              .symbolVariant(selected ? .fill : .none)
              .font(.system(size: 19, weight: selected ? .semibold : .regular))
            Text(section.rawValue).font(PSFont.body(14, selected ? .bold : .regular, relativeTo: .footnote))
          }
          .foregroundStyle(selected ? Color.psSolid : Color.psMuted)
          .frame(maxWidth: .infinity, minHeight: 52)
          .overlay(alignment: .top) {
            if selected { Capsule().fill(Color.psSolid).frame(width: 24, height: 2) }
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("section-\(section.rawValue)")
        .accessibilityLabel(section.rawValue)
        .accessibilityValue("Tab")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
      }
    }
    .padding(.top, 3)
    .background(Color.psPlate.ignoresSafeArea(edges: .bottom))
    .overlay(alignment: .top) { Divider() }
  }
}
