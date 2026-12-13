import Foundation
import KubbEngine
import Notation
import Observation
import PitchsideModel

/// The app's state: the files on this phone, the notation reader, and the engine's
/// version. One, on the main actor.
@MainActor @Observable
final class AppModel {
  let store: GameStore
  let version: VersionLabel
  /// Why the engine did not start, if it did not (shown in Games).
  let engineProblem: String?
  @ObservationIgnored private let reader: NotationReader?
  @ObservationIgnored let scorers: ScorerFactory
  /// The scorer's Throwing Wood account and its games (1.1.0).
  let throwingWood: ThrowingWoodAccountModel

  /// Where Files shows the finished games' copies, once the first pass has run.
  private(set) var filesPlace: GameMirror.Place.Kind?
  /// That folder, where Open file starts.
  private(set) var filesFolder: URL?
  @ObservationIgnored private var mirror: GameMirrorService?

  private(set) var recoveryProblem: String?
  private(set) var games: [Game] = []
  private(set) var roster: [SavedName] = []
  /// The bundled reference games, read once. Never in the store: not in `games`, the
  /// roster or `totals()`.
  let references: [ReferenceEntry]
  /// Each finished game as the reader read it, filled in off the main actor.
  private(set) var reads: [UUID: GameRead] = [:]
  /// Why a finished game's file was not read (too large, refused, or too slow before).
  private(set) var readProblems: [UUID: String] = [:]
  /// The text each read is of, so a file is read again only when it changes.
  @ObservationIgnored private var readTexts: [UUID: String] = [:]
  @ObservationIgnored private let quarantine: ReadQuarantine

  /// `mirrored`: keep a copy of each finished game where Files shows it (the real store
  /// only, never the demo's invented games).
  init(store: GameStore, mirrored: Bool = false, throwingWood service: (any ThrowingWoodService)? = nil) {
    self.store = store
    quarantine = ReadQuarantine(root: store.root)
    let info = Bundle.main.infoDictionary ?? [:]
    let app = info["CFBundleShortVersionString"] as? String ?? "0.1"
    let build = info["CFBundleVersion"] as? String
    // Boot the engine once to prove it runs here, and show its own version.
    var engineVersion = "?"
    var problem: String?
    do {
      engineVersion = try Engine(appVersion: app).engineVersion
    } catch {
      problem = "\(error)"
      engineVersion = (try? Engine.bundledManifest().version) ?? "?"
    }
    version = VersionLabel(app: app, engine: engineVersion, build: build)
    engineProblem = problem
    reader = try? NotationReader()
    references = reader.map(Self.readReferences) ?? []
    scorers = RecordScorer.Factory(appVersion: app)
    throwingWood = ThrowingWoodAccountModel(
      service: service ?? ThrowingWoodClient(appVersion: app, session: KeychainSession()))
    for game in store.games() where store.needsReplay(game) {
      do { _ = try scorers.scorer(for: game, store: store) }
      catch { recoveryProblem = "Could not rebuild a saved game. \(error)" }
    }
    if mirrored, let local = try? GameMirrorService.localDocuments() {
      mirror = GameMirrorService(
        mirror: GameMirror(index: store.root.appending(path: "mirror.json")), local: local,
        cloud: GameMirrorService.iCloudDocuments
      ) { [weak self] report in
        Task { @MainActor in
          self?.filesPlace = report.place
          self?.filesFolder = report.folder
        }
      }
    }
    refresh()
  }

  func refresh() {
    let saved = store.games()
    // JavaScriptCore runs when the files change, off the main actor, outside SwiftUI's
    // lazy row layout. A file over the size limits, or one that failed or was too slow
    // before (the quarantine), is not read: it says why once, and stays as it is.
    var due: [(id: UUID, text: String)] = []
    for game in saved where game.status == .finished {
      let text: String
      do { text = try FileLimits.text(at: store.fileURL(game.id)) }
      catch let refusal as OpenRefusal { unread(game.id, why: refusal.description); continue }
      catch { continue }
      guard readTexts[game.id] != text else { continue }
      readTexts[game.id] = text
      if let why = quarantine.refusal(game.id, text: text) { unread(game.id, why: why); continue }
      due.append((game.id, text))
    }
    games = saved
    roster = store.roster().sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    syncFiles()
    if !due.isEmpty { Task { await read(due) } }
  }

  private func unread(_ id: UUID, why: String) {
    reads[id] = nil
    readProblems[id] = why
  }

  /// Reads each file off the main actor, one after another, marking each in the
  /// quarantine while it is read, so a read the app never finished is not tried again
  /// on the next launch.
  private func read(_ due: [(id: UUID, text: String)]) async {
    for (id, text) in due {
      guard readTexts[id] == text else { continue }
      quarantine.begin(id, text: text)
      do {
        let read = try await BackgroundReader.read(text)
        guard readTexts[id] == text else { continue }
        quarantine.succeeded(id)
        reads[id] = read
        readProblems[id] = nil
      } catch OpenRefusal.busy {
        guard readTexts[id] == text else { continue }
        // This file never reached the parser. Leave it eligible for the next refresh.
        quarantine.forget(id)
        readTexts[id] = nil
        unread(id, why: OpenRefusal.busy.description)
      } catch {
        guard readTexts[id] == text else { continue }
        let why = Self.words(error)
        quarantine.failed(id, text: text, why: why)
        unread(id, why: why)
      }
    }
  }

  /// Forgets a failed read of this game and reads its file again.
  func readAgain(_ game: Game) {
    quarantine.forget(game.id)
    readTexts[game.id] = nil
    readProblems[game.id] = nil
    refresh()
  }

  static func words(_ error: any Error) -> String {
    switch error {
    case let refusal as OpenRefusal: refusal.description
    case let refusal as NotationError: refusal.description
    default: "Pitchside could not read this file."
    }
  }

  /// Brings the copies in Files up to date, off the main thread. Called after every
  /// refresh, when the app comes back to the front and when the iCloud account changes.
  func syncFiles() {
    mirror?.update(from: store.root)
  }

  /// Every unfinished game, newest first.
  var playing: [Game] { games.filter { $0.status == .playing } }
  /// Finished games, newest first.
  var finished: [Game] { games.filter { $0.status == .finished } }
  /// Finished games played on grass: Recent games, Stats and the totals. Never a Throwing
  /// Wood game (Jamie, 2026-12-12).
  var realFinished: [Game] { finished.realGames }
  /// Throwing Wood games on this phone: fetched from the account or opened from a file.
  var throwingWoodFiles: [Game] { finished.throwingWoodGames }

  func game(_ id: UUID) -> Game? { games.first { $0.id == id } ?? store.game(id) ?? reference(id)?.game }

  func reference(_ id: UUID) -> ReferenceEntry? { references.first { $0.id == id } }

  /// Each listed game the reader reads; a file it refuses is left out.
  private static func readReferences(_ reader: NotationReader) -> [ReferenceEntry] {
    ReferenceGames.all().compactMap { reference in
      guard let read = try? reader.read(reference.text) else { return nil }
      return ReferenceEntry(reference: reference, game: ReferenceGames.game(reference, read: read), read: read)
    }
  }

  // MARK: Files and reading

  /// The game's notation: its file, or for a game on the pitch what its scorer has so far.
  func text(_ game: Game) -> String {
    if game.isReference, let entry = reference(game.id) { return entry.reference.text }
    if readProblems[game.id] != nil { return (try? FileLimits.text(at: store.fileURL(game.id))) ?? "" }
    if let text = store.fileText(game.id) { return text }
    if game.status == .playing, let scorer = try? scorers.scorer(for: game, store: store) {
      return (try? scorer.notation()) ?? ""
    }
    return GameFile.headers(for: game, appVersion: version.app)
  }

  /// The game read by pk-kubb-score's reader (nil when it has no turns yet).
  func read(_ game: Game) -> GameRead? {
    if game.isReference { return reference(game.id)?.read }
    return reads[game.id]
  }

  /// Why this game's file was not read, if it was not.
  func readProblem(_ game: Game) -> String? { game.isReference ? nil : readProblems[game.id] }

  /// Read the last saved throw, including a draft on the pitch, without opening a scorer.
  func playByPlay(_ game: Game, analysis cached: Analysis? = nil) throws -> GameReplay {
    let analysis: Analysis
    if let cached { analysis = cached }
    else if game.isReference, let entry = reference(game.id) { analysis = entry.read.analysis }
    else if let why = readProblems[game.id] { throw NotationError.notAGame(why) }
    else if let reader, let text = try? FileLimits.text(at: store.fileURL(game.id)) {
      // The background read when it is of this text; a draft on the pitch is read here.
      if let read = reads[game.id], readTexts[game.id] == text { analysis = read.analysis }
      else { analysis = try reader.read(text).analysis }
    }
    else { throw NotationError.notAGame("The game file could not be read.") }
    let replay = game.isImported ? GameReplay(analysis) : try GameReplay(analysis, journal: store.log(game.id))
    guard !replay.steps.isEmpty else { throw NotationError.notAGame("There are no recorded plays yet.") }
    return replay
  }

  /// Opens a game file from elsewhere, off the main actor: the file within the size
  /// limits, then the reader with a time limit (`FileLimits`). Cancelling stops the wait.
  /// Throws a refusal the user can read (`words`), and keeps nothing unless the file reads.
  func open(url: URL) async throws -> Game {
    // Cancel releases the card at once, even while a file provider is still loading.
    let text = try await BackgroundReader.load(url)
    try Task.checkCancellation()
    let read = try await BackgroundReader.read(text)
    try Task.checkCancellation()
    let game = try store.keep(fileText: text, named: url.lastPathComponent, read: read)
    readTexts[game.id] = text
    reads[game.id] = read
    refresh()
    AppCounter.shared.count(.action(.fileImported))
    return game
  }

  /// A Throwing Wood game's score sheet, kept on this phone: fetched the first time, the
  /// copy after. Nil when the game has none (its row says why).
  func openThrowingWood(_ row: ThrowingWoodGame) async throws -> Game? {
    let game = try await throwingWood.sheet(row, store: store)
    if game != nil { refresh() }
    return game
  }

  func delete(_ game: Game) {
    try? store.delete(game.id)
    quarantine.forget(game.id)
    reads[game.id] = nil
    readTexts[game.id] = nil
    readProblems[game.id] = nil
    refresh()
  }

  // MARK: Roster

  @discardableResult
  func save(name: String) -> SavedName? {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let saved = try? store.save(name: trimmed)
    refresh()
    return saved
  }

  func rename(_ key: UUID, to name: String) {
    try? store.rename(key, to: name)
    refresh()
  }

  func forget(_ key: UUID) {
    try? store.forget(key)
    refresh()
  }

  /// Every saved name's totals across finished games.
  func totals() -> [UUID: NameTotals] {
    NameTotals.across(realFinished.compactMap { g in read(g).map { (g, $0) } })
  }

  // MARK: A new game

  /// A new game's draft: the last game's options, empty teams, and the capture a new
  /// game starts with: the turn and where kubbs stand (the design review's call).
  func draft() -> Game {
    let last = games.first { !$0.isImported }
    return Game(options: last?.options ?? GameOptions(), capture: Capture(stand: true))
  }

  func saveDraft(_ game: Game) {
    try? store.save(game)
  }

  func discardDraft(_ game: Game) {
    if store.game(game.id)?.status == .setup { try? store.delete(game.id) }
    refresh()
  }

  /// Starts scoring: the game goes on the pitch and its log starts. The game's start is
  /// now (the file's `Start`).
  func start(_ game: Game) throws -> LiveScorer {
    var game = game
    game.created = .now
    try store.save(game)
    let scorer = try scorers.scorer(for: game, store: store)
    refresh()
    AppCounter.shared.count(.action(.gameStarted))
    return scorer
  }

  func scorer(for game: Game) throws -> LiveScorer {
    try scorers.scorer(for: game, store: store)
  }
}

/// A reference game with the game and reading the app shows for it.
struct ReferenceEntry: Identifiable {
  let reference: ReferenceGame
  let game: Game
  let read: GameRead
  var id: UUID { reference.id }
  var credit: ReferenceCredit { ReferenceCredit(headers: read.analysis.headers) }
}
