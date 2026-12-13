#if DEBUG
  import Foundation
  import PitchsideModel

  /// A Throwing Wood account that never reaches the network: Debug builds use it unless
  /// launched with `-PitchsideLiveAPI`, so the simulator, the UI tests and the screenshots
  /// never sign in to production. `-PitchsideTWSignedIn` starts signed in. Every name is
  /// made up; any email and the code 123456 sign in.
  @MainActor final class DemoThrowingWood: ThrowingWoodService {
    private var signedIn = ProcessInfo.processInfo.arguments.contains("-PitchsideTWSignedIn")
    private let account = ThrowingWoodAccount(
      id: "demoaccount00000", tag: "#K7QM3RXT", email: "player@example.com", name: "Wren")

    var holdsSession: Bool { signedIn }

    func start(email: String) async throws {
      try await Task.sleep(for: .milliseconds(300))
    }

    func verify(email: String, code: String) async throws -> ThrowingWoodAccount {
      try await Task.sleep(for: .milliseconds(300))
      guard AccountInput.cleanCode(code) == "123456" else { throw ThrowingWoodError("bad-code") }
      signedIn = true
      return account
    }

    func me() async throws -> ThrowingWoodAccount? { signedIn ? account : nil }

    func signOut() async { signedIn = false }

    func games(cursor: String?) async throws -> ThrowingWoodGamesPage {
      guard signedIn else { throw ThrowingWoodError.signedOut }
      try await Task.sleep(for: .milliseconds(200))
      let day: TimeInterval = 86_400
      let now = Date.now
      func p(_ n: String, bot: String? = nil) -> ThrowingWoodGame.Player { .init(name: n, bot: bot) }
      return ThrowingWoodGamesPage(
        games: [
          .init(
            tag: "#AAAA2222", at: now.addingTimeInterval(-0.1 * day), kind: .pitch, won: true,
            pitch: "Lantern Hollow", with: [p("Tomas")], vs: [p("Ivo"), p("Maren")]),
          .init(
            tag: "#BBBB3333", at: now.addingTimeInterval(-1.2 * day), kind: .device, won: false,
            vs: [p("Pro Bot", bot: "pro")]),
          .init(
            tag: "#CCCC4444", at: now.addingTimeInterval(-6 * day), kind: .pitch, won: true,
            pitch: "Tumblecone Green", vs: [p("Kit")]),
          .init(
            tag: nil, at: now.addingTimeInterval(-9 * day), kind: .watched, pitch: "Birch Court",
            vs: [p("Bram"), p("Linnea")], split: 1),
          .init(
            tag: "#DDDD5555", at: now.addingTimeInterval(-400 * day), kind: .device, won: true,
            vs: [p("Club Bot", bot: "club")]),
        ], next: nil)
    }

    func sheet(game tag: String) async throws -> ThrowingWoodSheet {
      guard signedIn else { throw ThrowingWoodError.signedOut }
      try await Task.sleep(for: .milliseconds(300))
      if tag == "#CCCC4444" { throw ThrowingWoodError("no-sheet") }
      return ThrowingWoodSheet(tag: tag, name: "", text: Demo.sixPack)
    }
  }
#endif
