import Foundation
import Observation

/// The scorer's Throwing Wood account on this phone, and its games: the sign-in steps,
/// the paged list, and each game's sheet fetched once and kept as an opened file, so it
/// opens offline after (1.1.0). On the main actor; the screens watch it.
@MainActor @Observable
public final class ThrowingWoodAccountModel {
  public enum Phase: Equatable, Sendable {
    /// Not known yet (asking the api on launch).
    case checking
    case signedOut
    /// A code was mailed to this address.
    case codeSent(email: String)
    case signedIn(ThrowingWoodAccount)
  }

  public private(set) var phase: Phase
  /// The screen's one line of trouble, in plain words; nil when all is well.
  public private(set) var problem: String?
  /// A call is on its way (the buttons wait).
  public private(set) var busy = false

  public private(set) var games: [ThrowingWoodGame] = []
  public private(set) var next: String?
  public private(set) var loaded = false
  public private(set) var loading = false
  public private(set) var listProblem: String?
  /// Games the api had no sheet for, by tag, with why.
  public private(set) var noSheet: [String: String] = [:]
  /// The tag whose sheet is being fetched.
  public private(set) var opening: String?

  @ObservationIgnored let service: any ThrowingWoodService
  @ObservationIgnored let now: () -> Date

  public init(service: any ThrowingWoodService, now: @escaping () -> Date = Date.init) {
    self.service = service
    self.now = now
    phase = service.holdsSession ? .checking : .signedOut
  }

  public var account: ThrowingWoodAccount? {
    if case .signedIn(let a) = phase { return a }
    return nil
  }

  /// Asks the api who is signed in (on launch and when the section opens).
  public func check() async {
    guard service.holdsSession else { return signedOut() }
    do {
      if let a = try await service.me() { phase = .signedIn(a) } else { signedOut() }
    } catch {
      // Offline: keep what was known; the list says so when it tries.
      if phase == .checking { phase = .signedOut; problem = (error as? ThrowingWoodError)?.words }
    }
  }

  // MARK: Signing in

  /// Mails a code to `email`.
  public func sendCode(to email: String) async {
    guard AccountInput.validEmail(email) else { problem = ThrowingWoodError("bad-email").words; return }
    await run {
      try await self.service.start(email: email)
      self.phase = .codeSent(email: email.trimmingCharacters(in: .whitespacesAndNewlines))
    }
  }

  /// Signs in with the mailed code.
  public func verify(code: String) async {
    guard case .codeSent(let email) = phase else { return }
    guard AccountInput.validCode(code) else { problem = ThrowingWoodError("bad-code").words; return }
    await run {
      let account = try await self.service.verify(email: email, code: code)
      self.phase = .signedIn(account)
      self.forgetList()
    }
  }

  /// Back to the email field (a wrong address, or a code that never came).
  public func startOver() {
    problem = nil
    if case .codeSent = phase { phase = .signedOut }
  }

  public func signOut() async {
    busy = true
    await service.signOut()
    busy = false
    signedOut()
  }

  private func signedOut() {
    phase = .signedOut
    forgetList()
  }

  private func forgetList() {
    games = []
    next = nil
    loaded = false
    listProblem = nil
    noSheet = [:]
  }

  private func run(_ work: @escaping @MainActor () async throws -> Void) async {
    busy = true
    problem = nil
    defer { busy = false }
    do { try await work() } catch let error as ThrowingWoodError {
      if error == .signedOut { signedOut() }
      problem = error.words
    } catch is CancellationError {
    } catch {
      problem = ThrowingWoodError("failed").words
    }
  }

  // MARK: The list

  /// The first page again (pull to refresh, and the section's first showing).
  public func refresh() async {
    guard account != nil, !loading else { return }
    await load(cursor: nil)
  }

  /// The next 20.
  public func loadMore() async {
    guard account != nil, !loading, let next else { return }
    await load(cursor: next)
  }

  private func load(cursor: String?) async {
    loading = true
    defer { loading = false }
    do {
      let page = try await service.games(cursor: cursor)
      games = cursor == nil ? page.games : games + page.games.filter { g in !games.contains { $0.id == g.id } }
      next = page.next
      loaded = true
      listProblem = nil
    } catch let error as ThrowingWoodError {
      if error == .signedOut { return signedOut() }
      listProblem = error == ThrowingWoodError("offline")
        ? "Could not reach Throwing Wood. Pull to try again."
        : "Your games did not load. Pull to try again."
    } catch {}
  }

  /// Why `game` cannot open a sheet, or nil when it can (or is kept already).
  public func noSheet(_ game: ThrowingWoodGame, store: GameStore) -> String? {
    if let tag = game.tag, store.game(throwingWoodTag: tag) != nil { return nil }
    if let tag = game.tag, let why = noSheet[tag] { return why }
    return game.noSheet(now: now())
  }

  /// The game kept for `game`'s sheet: the copy on this phone, else fetched now, read off
  /// the main actor and kept as an opened file. Nil when there is none to have (the row
  /// then says why) or the scorer was signed out.
  public func sheet(_ game: ThrowingWoodGame, store: GameStore) async throws -> Game? {
    guard let tag = game.tag.flatMap(Tag.read) else { return nil }
    if let kept = store.game(throwingWoodTag: tag) { return kept }
    guard opening == nil else { return nil }
    opening = tag
    defer { opening = nil }
    do {
      let sheet = try await service.sheet(game: tag)
      try FileLimits.check(sheet.text)
      let read = try await BackgroundReader.read(sheet.text)
      if let kept = store.game(throwingWoodTag: tag) { return kept }
      return try store.keep(fileText: sheet.text, named: Self.fileName(sheet), read: read, throwingWoodTag: tag)
    } catch let error as ThrowingWoodError {
      switch error.code {
      case "no-sheet", "no-game":
        noSheet[tag] = "No score sheet for this game."
        return nil
      case "signed-out":
        signedOut()
        return nil
      default: throw error
      }
    }
  }

  /// "Throwing Wood K7QM3RXT.txt", or the api's name when it gives a plain one.
  static func fileName(_ sheet: ThrowingWoodSheet) -> String {
    let name = sheet.name.trimmingCharacters(in: .whitespacesAndNewlines)
    let safe = !name.isEmpty && name.count <= 80 && !name.contains("/") && !name.hasPrefix(".")
    return safe ? name : "Throwing Wood \(Tag.code(sheet.tag) ?? "game").txt"
  }
}
