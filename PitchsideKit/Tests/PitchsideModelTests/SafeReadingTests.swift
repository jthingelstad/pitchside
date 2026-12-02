import Foundation
import KubbEngine
import Notation
import Testing

@testable import PitchsideModel

/// A crafted file: a long run of spaces inside the player headers, the shape that made
/// pk-kubb-score's reader (before v2-2026.11.1) and Pitchside's roster pattern take
/// quadratic time. 120 KB took the old reader over half a minute.
func hostileGame(spaces: Int) -> String {
  let run = String(repeating: " ", count: spaces)
  return """
    [Team A Players "a\(run)b"]
    [Team B Players "c\(run)(d"]
    [Scored by "Throwing Wood 0.0.1"]

    1. 0I a:B

    """
}

func seconds(_ body: () async throws -> Void) async rethrows -> Double {
  let start = ContinuousClock.now
  try await body()
  let d = ContinuousClock.now - start
  return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
}

// Several journeys use the same process-wide reader and provider slots.
@Suite(.serialized) struct HostileFileTests {
  @Test func systemHandoffAcceptsOnlyLocalNotationDocuments() throws {
    #expect(FileLimits.acceptsHandoff(URL(filePath: "/tmp/score.PKN")))
    #expect(!FileLimits.acceptsHandoff(URL(filePath: "/tmp/score.txt")))
    for address in ["https://example.com/score.pkn", "file://example.com/score.pkn", "pitchside://score.pkn"] {
      let url = try #require(URL(string: address))
      #expect(!FileLimits.acceptsHandoff(url))
    }
  }

  @Test func aSharedNotationFileOpensAsItsOwnScoreSheet() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try GameStore(root: root)
    let url = root.appending(path: "finished.pkn")
    let score = """
      [Notation "2"]
      [Event "Throwing Wood"]
      [Team A "Tall Cedar"]
      [Team B "Bright Maple"]
      [Win "Team A"]
      [Scored by "Throwing Wood 1.3.0"]

      1. 0I B B B B B K

      """
    try Data(score.utf8).write(to: url)
    #expect(FileLimits.acceptsHandoff(url))
    let text = try await BackgroundReader.load(url)
    let read = try await BackgroundReader.read(text)
    let game = try store.keep(fileText: text, named: url.lastPathComponent, read: read)
    #expect(game.isImported)
    #expect(game.status == .finished)
    #expect(game.team(.A).name == "Tall Cedar")
    #expect(store.fileText(game.id) == score)
    #expect(store.games().map(\.id) == [game.id])
    let directory = root.appending(path: "not-a-file.pkn")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    await #expect(throws: OpenRefusal.unreadable("Choose a game file.")) {
      try await BackgroundReader.load(directory)
    }
  }

  /// The vendored reader, with no caps in front of it, reads the 120 KB file in
  /// linear time.
  @Test func theReaderItselfIsLinear() async throws {
    let reader = try NotationReader()
    let t = await seconds { _ = try? reader.read(hostileGame(spaces: 120_000)) }
    // Under a second alone; the old reader took over half a minute.
    #expect(t < 5)
  }

  /// Opened as a file, it is refused for its line length before the reader sees it,
  /// with words a person can read.
  @Test func aLongLineIsRefusedKindly() async throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "hostile-\(UUID().uuidString).txt")
    try Data(hostileGame(spaces: 120_000).utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    var refusal: OpenRefusal?
    let t = await seconds {
      do { _ = try FileLimits.text(at: url) } catch let e as OpenRefusal { refusal = e } catch {}
    }
    #expect(t < 1)
    #expect(refusal == .lineTooLong(line: 1, length: 120_000 + 21))
    #expect(refusal?.description.contains("Pitchside opens files whose lines are up to") == true)
  }

  /// A file over 256 KB is refused by its size, without being read whole.
  @Test func aSheetDrawsAtMostItsLineCap() {
    let game = "[Notation \"2\"]\n\n1. B -\n"
    #expect(SheetText.shown(game) == (game, 0))
    let full = String(repeating: "# n\n", count: SheetText.maxLines)
    #expect(SheetText.shown(full) == (full, 0))
    #expect(SheetText.shown(full + "# n") == (full.dropLast().description, 1))
    let crafted = String(repeating: "# n\n", count: 60_000)
    let shown = SheetText.shown(crafted)
    #expect(shown.hiddenLines == 60_000 - SheetText.maxLines)
    #expect(shown.text.split(separator: "\n", omittingEmptySubsequences: false).count == SheetText.maxLines)
    #expect(crafted.hasPrefix(shown.text))
    let windows = SheetText.shown(String(repeating: "# n\r\n", count: 1_000))
    #expect(windows == (String(repeating: "# n\r\n", count: SheetText.maxLines - 1) + "# n", 600))
  }

  @Test func aLargeFileIsRefused() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "large-\(UUID().uuidString).txt")
    try Data(String(repeating: "1. 0I a:B\n", count: 60_000).utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(throws: OpenRefusal.tooLarge(bytes: 600_000)) { try FileLimits.text(at: url) }
    #expect(OpenRefusal.tooLarge(bytes: 600_000).description.contains("much larger than any game"))
  }

  /// Every archived game Pitchside ships is far inside the limits.
  @Test func theReferenceGamesAreWellInside() throws {
    for game in ReferenceGames.all() {
      try FileLimits.check(game.text)
      #expect(game.text.utf8.count * 50 < FileLimits.maxBytes)
    }
  }

  /// Just inside the caps, the background reader answers in bounded time.
  @Test func theBackgroundReaderIsBounded() async throws {
    let text = hostileGame(spaces: FileLimits.maxLineLength - 40)
    try FileLimits.check(text)
    // The bound is the reader's own limit: it answers, rather than timing out. (No wall
    // clock here: on a busy runner the other suites hold up the test's own thread.)
    let read = try await BackgroundReader.read(text)
    #expect(read.analysis.rows.count == 1)
  }

  /// A read past its time is a refusal, not a wait.
  @Test func aSlowReadTimesOut() async throws {
    let text = ReferenceGames.all()[0].text
    let slow: @Sendable (String) throws -> GameRead = { text in
      Thread.sleep(forTimeInterval: 10)
      return try NotationReader().read(text)
    }
    // The slow reader would answer after ten seconds; the limit answers first.
    await #expect(throws: OpenRefusal.timedOut) {
      try await BackgroundReader.read(text, timeout: .milliseconds(200), slots: DispatchSemaphore(value: 1), using: slow)
    }
    #expect(OpenRefusal.timedOut.description == "Pitchside took too long reading this file and stopped. It may not be a game of kubb.")
  }

  /// Cancelling the wait answers at once.
  @Test func aReadCanBeCancelled() async throws {
    let task = Task { try await BackgroundReader.read(ReferenceGames.all()[0].text, timeout: .seconds(30)) }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
  }

  /// A file provider that stalls: Cancel stops the wait at once, and the clock stops it
  /// too (Codex on pull request 23).
  @Test func aStalledLoadCanBeCancelledOrTimesOut() async throws {
    let slots = DispatchSemaphore(value: 2)
    let stalled: @Sendable () throws -> String = { Thread.sleep(forTimeInterval: 10); return "" }
    let task = Task { try await BackgroundReader.load(timeout: .seconds(30), slots: slots, using: stalled) }
    try await Task.sleep(for: .milliseconds(50))
    task.cancel()
    // Cancelled, not the stalled loader's empty text ten seconds on.
    await #expect(throws: CancellationError.self) { try await task.value }
    await #expect(throws: OpenRefusal.timedOut) {
      try await BackgroundReader.load(timeout: .milliseconds(200), slots: slots, using: stalled)
    }
  }

  @Test(arguments: [true, false])
  func aTimedOutOrCancelledWorkerKeepsItsSlotUntilItReturns(cancel: Bool) async throws {
    let slots = DispatchSemaphore(value: 1)
    let release = DispatchSemaphore(value: 0)
    let started = AsyncStream<Void>.makeStream()
    let load = Task {
      try await BackgroundReader.load(timeout: cancel ? .seconds(30) : .milliseconds(50), slots: slots) {
        started.continuation.yield()
        release.wait()
        return "late"
      }
    }
    var starts = started.stream.makeAsyncIterator()
    _ = await starts.next()
    if cancel {
      load.cancel()
      await #expect(throws: CancellationError.self) { try await load.value }
    } else {
      await #expect(throws: OpenRefusal.timedOut) { try await load.value }
    }

    for _ in 0..<10 {
      await #expect(throws: OpenRefusal.busy) {
        try await BackgroundReader.load(timeout: .seconds(1), slots: slots) {
          Issue.record("An extra loader started while the previous loader was still running")
          return ""
        }
      }
    }
    release.signal()
    // Once the worker returns, the very same slot can load the next file.
    for _ in 0..<100 {
      do {
        let text = try await BackgroundReader.load(timeout: .seconds(1), slots: slots) { "ready" }
        #expect(text == "ready")
        return
      } catch OpenRefusal.busy { try await Task.sleep(for: .milliseconds(10)) }
    }
    Issue.record("The loader did not release its slot")
  }

  /// And a file loads within its limits.
  @Test func aFileLoads() async throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "good-\(UUID().uuidString).txt")
    let text = ReferenceGames.all()[0].text
    try Data(text.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(try await BackgroundReader.load(url) == text)
  }

  /// And a good file reads, off the main actor, as the reader reads it in place.
  @Test func aGoodFileReads() async throws {
    let text = ReferenceGames.all()[0].text
    let read = try await BackgroundReader.read(text)
    #expect(try read.analysis.rows.count == NotationReader().read(text).analysis.rows.count)
  }
}

@Suite struct QuarantineTests {
  /// A file that failed is not read again on the next launch, until its text changes.
  @Test func aFailedFileIsNotReadAgain() throws {
    let root = try scratch().root
    let id = UUID()
    let text = hostileGame(spaces: 10)
    do {
      let q = ReadQuarantine(root: root)
      q.begin(id, text: text)
      q.failed(id, text: text, why: OpenRefusal.timedOut.description)
    }
    let next = ReadQuarantine(root: root)
    #expect(next.refusal(id, text: text) == OpenRefusal.timedOut.description)
    #expect(next.refusal(id, text: text + "2. 0I c:-\n") == nil)
    next.forget(id)
    #expect(ReadQuarantine(root: root).refusal(id, text: text) == nil)
  }

  /// A read the app never finished (stopped or crashed part way) counts as failed.
  @Test func aReadThatNeverFinishedCountsAsFailed() throws {
    let root = try scratch().root
    let id = UUID()
    let text = hostileGame(spaces: 10)
    ReadQuarantine(root: root).begin(id, text: text)
    let next = ReadQuarantine(root: root)
    #expect(next.refusal(id, text: text) == OpenRefusal.timedOut.description)
    #expect(next.entries[id]?.reading == false)
  }

  /// A read that succeeds leaves nothing behind.
  @Test func aGoodReadLeavesNothing() throws {
    let root = try scratch().root
    let id = UUID()
    let q = ReadQuarantine(root: root)
    q.begin(id, text: "x")
    q.succeeded(id)
    #expect(ReadQuarantine(root: root).entries.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "unreadable.json").path))
  }
}

/// Games saved by Pitchside 1.0.0 on engine 1.1.0 (Fixtures/saved-1.0.0: every record
/// fixture game finished, the worked example with an undo, a redo and an undone
/// correction in its journal, and the example again part way, still on the pitch).
@Suite struct SavedByOneZeroZeroTests {
  func store() throws -> GameStore {
    let fixture = Bundle.module.url(forResource: "Fixtures/saved-1.0.0", withExtension: nil)!
    let root = FileManager.default.temporaryDirectory.appending(path: "pitchside-saved-\(UUID().uuidString)")
    try FileManager.default.copyItem(at: fixture, to: root)
    return try GameStore(root: root)
  }

  /// Each one opens on this engine and rebuilds to the same file, byte for byte, with
  /// nothing refused and nothing lost: the journal is the setup and the events, which
  /// record mode reads as it did (it keeps no snapshot).
  @Test func everySavedGameOpensTheSame() throws {
    let store = try store()
    let games = store.games()
    #expect(games.count == 12)
    for game in games {
      let saved = try #require(store.fileText(game.id))
      let records = try store.log(game.id).events.count
      let scorer = try RecordScorer(game: game, store: store, appVersion: "1.0.1", zone: .gmt, stampTimes: false)
      #expect(scorer.text == saved, "\(game.id)")
      #expect(scorer.state.over == (game.status == .finished))
      #expect(store.game(game.id)?.status == game.status)
      // opening it added nothing to its journal
      #expect(try store.log(game.id).events.count == records)
      let read = try NotationReader().read(saved)
      #expect(read.analysis.rows.count == scorer.rows.count)
    }
  }

  /// The game left on the pitch carries on to the same finish as the whole example.
  @Test func theGameOnThePitchCarriesOn() throws {
    let store = try store()
    let game = try #require(store.games().first { $0.status == .playing })
    let scorer = try RecordScorer(game: game, store: store, appVersion: "1.0.1", zone: .gmt, stampTimes: false)
    let example = RecordFixture.named("example")
    #expect(scorer.records.count == 20)
    for e in example.events.dropFirst(20) { _ = try scorer.add(e.object!) }
    #expect(scorer.state.over && scorer.winner == example.winner)
    // The same turns as the whole example, as the engine itself wrote them.
    #expect(Self.turns(scorer.text) == Self.turns(example.text))
    // Undo still reaches back into what 1.0.0 recorded.
    try scorer.undo()
    #expect(!scorer.state.over)
  }

  static func turns(_ text: String) -> [Substring] {
    text.split(separator: "\n").filter { !$0.hasPrefix("[") }
  }
}
