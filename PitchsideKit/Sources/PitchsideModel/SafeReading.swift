import CryptoKit
import Foundation
import Notation

// Reading a game file Pitchside did not write is reading untrusted input. Three guards
// keep one bad file from hurting the app:
//
// - `FileLimits`: a file and each of its lines have a size cap, checked before the
//   reader sees the text. Planet Kubb's largest archived game is 1,747 bytes with a
//   longest line of 319 characters; a game with points on every position line is a few
//   times that. The caps are about 150 and 25 times those, and far under what
//   pk-kubb-score's docs/notation-2.md ("Size") says a reader may refuse.
// - `BackgroundReader`: the reader runs off the main actor with a time limit, and the
//   caller can stop waiting for it.
// - `ReadQuarantine`: a saved file that failed, timed out or was being read when the
//   app last stopped is not read again on the next launch, until its text changes.

/// Why a file was not opened, in words for the person who picked it.
public enum OpenRefusal: Error, Equatable, CustomStringConvertible, Sendable {
  case tooLarge(bytes: Int)
  case lineTooLong(line: Int, length: Int)
  case notText
  case timedOut
  case busy
  case unreadable(String)

  public var description: String {
    switch self {
    case .tooLarge(let bytes):
      "This file is \(Self.size(bytes)), much larger than any game of kubb. Pitchside opens game files up to \(Self.size(FileLimits.maxBytes))."
    case .lineTooLong(let line, let length):
      "Line \(line) of this file is \(length.formatted()) characters long, far longer than any line of a game. Pitchside opens files whose lines are up to \(FileLimits.maxLineLength.formatted()) characters."
    case .notText:
      "This file is not text Pitchside can read."
    case .busy:
      "Pitchside is still opening other files. Try again in a moment."
    case .timedOut:
      "Pitchside took too long reading this file and stopped. It may not be a game of kubb."
    case .unreadable(let why):
      why
    }
  }

  static func size(_ bytes: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
  }
}

public enum FileLimits {
  /// The most bytes a game file may have: 256 KB.
  public static let maxBytes = 256 * 1024
  /// The most characters one line may have.
  public static let maxLineLength = 8 * 1024
  /// How long the reader may take on one file.
  public static let readTimeout: Duration = .seconds(10)

  /// iOS hands a shared score to this app as a local .pkn document.
  /// The Files picker can also open the existing plain-text exports.
  public static func acceptsHandoff(_ url: URL) -> Bool {
    guard url.isFileURL, url.pathExtension.lowercased() == "pkn" else { return false }
    let host = url.host()?.lowercased() ?? ""
    return host.isEmpty || host == "localhost"
  }

  /// The file's text, read no further than the cap allows. Throws an `OpenRefusal`.
  public static func text(at url: URL) throws -> String {
    guard url.isFileURL else { throw OpenRefusal.unreadable("Choose a local game file.") }
    let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard attributes.isRegularFile == true else { throw OpenRefusal.unreadable("Choose a game file.") }
    if let size = attributes.fileSize, size > maxBytes {
      throw OpenRefusal.tooLarge(bytes: size)
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
    if data.count > maxBytes { throw OpenRefusal.tooLarge(bytes: data.count) }
    guard let text = String(data: data, encoding: .utf8) else { throw OpenRefusal.notText }
    try check(text)
    return text
  }

  /// Throws an `OpenRefusal` when the text is over a cap.
  public static func check(_ text: String) throws {
    let bytes = text.utf8.count
    if bytes > maxBytes { throw OpenRefusal.tooLarge(bytes: bytes) }
    var line = 1, length = 0
    for c in text.utf8 {
      if c == 10 || c == 13 {
        line += c == 10 ? 1 : 0
        length = 0
      } else {
        length += 1
        if length > maxLineLength {
          // Count the whole line for the message.
          throw OpenRefusal.lineTooLong(line: line, length: lineLength(text, line: line))
        }
      }
    }
  }

  private static func lineLength(_ text: String, line: Int) -> Int {
    let lines = text.split(separator: "\n", maxSplits: line, omittingEmptySubsequences: false)
    return lines.count >= line ? lines[line - 1].utf8.count : 0
  }
}

/// The part of a game file a score sheet draws. SwiftUI lays a `Text` out on the main
/// thread, in time that grows with its lines: a file of 60,000 short comment lines,
/// inside `FileLimits`, held the sheet for about 25 seconds before it appeared. The
/// longest game in the Planet Kubb archive has 38 lines, so a sheet draws at most
/// `maxLines` and says how many more the file has. Sharing and the PDF keep the whole file.
public enum SheetText {
  public static let maxLines = 400

  /// The text to draw and how many lines of the file it leaves out (0 for a real game).
  public static func shown(_ text: String) -> (text: String, hiddenLines: Int) {
    let scalars = text.unicodeScalars
    var newlines = 0
    var cut: String.UnicodeScalarView.Index?
    var i = scalars.startIndex
    while i != scalars.endIndex {
      if scalars[i] == "\n" {
        newlines += 1
        if newlines == maxLines { cut = i }
      }
      i = scalars.index(after: i)
    }
    // A last line without a newline is a line too.
    let lines = scalars.last == "\n" ? newlines : newlines + 1
    guard var cut, lines > maxLines else { return (text, 0) }
    if cut > scalars.startIndex, scalars[scalars.index(before: cut)] == "\r" { cut = scalars.index(before: cut) }
    return (String(scalars[..<cut]), lines - maxLines)
  }
}

/// pk-kubb-score's reader, run off the main actor. Each read makes its own
/// `NotationReader` (one JavaScriptCore context; it loads in a few milliseconds), so
/// reads never share one across threads.
public enum BackgroundReader {
  // A second worker lets a healthy request proceed past one stalled request. File
  // providers and JavaScriptCore have separate limits so neither can exhaust the other.
  private static let loads = DispatchSemaphore(value: 2)
  private static let parses = DispatchSemaphore(value: 2)

  /// The file read, or an `OpenRefusal` (`.timedOut` after `timeout`), or the reader's
  /// own refusal (`NotationError`), or `CancellationError` when the task is cancelled.
  /// A read that times out or is cancelled runs on to its end in the background, and
  /// its answer is dropped: JavaScriptCore cannot be stopped part way.
  public static func read(_ text: String, timeout: Duration = FileLimits.readTimeout) async throws -> GameRead {
    try await read(text, timeout: timeout) { try NotationReader().read($0) }
  }

  /// The same with another reader (tests stand in a slow one).
  static func read(
    _ text: String, timeout: Duration, slots: DispatchSemaphore = parses, using reader: @escaping @Sendable (String) throws -> GameRead
  ) async throws -> GameRead {
    try FileLimits.check(text)
    return try await race(timeout: timeout, slots: slots) { try reader(text) }
  }

  /// A file's text within the limits (`FileLimits.text(at:)`), loaded off the main actor
  /// inside its security scope. Cancelling, or a file provider that stalls past
  /// `timeout`, stops the wait at once; the load itself runs on to its end.
  public static func load(_ url: URL, timeout: Duration = FileLimits.readTimeout) async throws -> String {
    try await load(timeout: timeout) {
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      return try FileLimits.text(at: url)
    }
  }

  /// The same with another loader (tests stand in a stalled one).
  static func load(
    timeout: Duration, slots: DispatchSemaphore = loads, using loader: @escaping @Sendable () throws -> String
  ) async throws -> String {
    try await race(timeout: timeout, slots: slots, loader)
  }

  /// Where time limits fire: a queue that only ever runs them.
  private static let clock = DispatchQueue(label: "pitchside.reader.clock", qos: .userInitiated)

  /// `work` on a queue of its own; its answer, or `.timedOut` after `timeout`, or
  /// `CancellationError` as soon as the task is cancelled, whichever comes first.
  private static func race<T: Sendable>(
    timeout: Duration, slots: DispatchSemaphore, _ work: @escaping @Sendable () throws -> T
  ) async throws -> T {
    let once = Once<Result<T, any Error>>()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
        once.set { continuation.resume(with: $0) }
        guard !Task.isCancelled else { once.finish(.failure(CancellationError())); return }
        guard slots.wait(timeout: .now()) == .success else { once.finish(.failure(OpenRefusal.busy)); return }
        DispatchQueue(label: "pitchside.reader.work", qos: .userInitiated).async {
          // Cancellation and timeout end the caller's wait. Only the worker returning
          // releases its slot, even if a provider stalls or the parser keeps running.
          let result = Result { try work() }
          slots.signal()
          once.finish(result)
        }
        let (s, a) = timeout.components
        let seconds = Double(s) + Double(a) / 1e18
        clock.asyncAfter(deadline: .now() + seconds) {
          once.finish(.failure(OpenRefusal.timedOut))
        }
      }
    } onCancel: {
      once.finish(.failure(CancellationError()))
    }
  }

  /// Resumes a continuation exactly once, whichever of the read, the clock or a
  /// cancellation comes first.
  private final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var resume: (@Sendable (Value) -> Void)?
    private var early: Value?
    private var done = false

    func set(_ resume: @escaping @Sendable (Value) -> Void) {
      lock.lock()
      if let early, !done {
        done = true
        lock.unlock()
        resume(early)
        return
      }
      self.resume = resume
      lock.unlock()
    }

    func finish(_ value: Value) {
      lock.lock()
      guard !done else { lock.unlock(); return }
      guard let resume else {
        // A cancellation before the continuation exists: keep it for `set`.
        if early == nil { early = value }
        lock.unlock()
        return
      }
      done = true
      self.resume = nil
      lock.unlock()
      resume(value)
    }
  }
}

/// Saved files the reader is not to read again: `unreadable.json` in the store's folder,
/// one entry per game, holding the sha256 of the text it is about. An entry is
/// `reading` while a read is under way; one still there when the app starts again
/// means that read never finished (the app was stopped or crashed in it), and counts as
/// failed. A changed text (a new sha256) is read again.
public final class ReadQuarantine {
  public struct Entry: Codable, Equatable, Sendable {
    public var sha256: String
    public var reading: Bool
    public var why: String
  }

  private let url: URL
  public private(set) var entries: [UUID: Entry]

  public init(root: URL) {
    url = root.appending(path: "unreadable.json")
    let saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([UUID: Entry].self, from: $0) } ?? [:]
    // A read under way when the app last stopped never finished.
    entries = saved.mapValues { e in
      e.reading ? Entry(sha256: e.sha256, reading: false, why: OpenRefusal.timedOut.description) : e
    }
    if entries != saved { save() }
  }

  public static func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// Why this game's text is not read, when it failed before.
  public func refusal(_ id: UUID, text: String) -> String? {
    guard let e = entries[id], !e.reading, e.sha256 == Self.digest(text) else { return nil }
    return e.why
  }

  /// A read of this text is starting.
  public func begin(_ id: UUID, text: String) {
    entries[id] = Entry(sha256: Self.digest(text), reading: true, why: "")
    save()
  }

  public func succeeded(_ id: UUID) {
    guard entries.removeValue(forKey: id) != nil else { return }
    save()
  }

  public func failed(_ id: UUID, text: String, why: String) {
    entries[id] = Entry(sha256: Self.digest(text), reading: false, why: why)
    save()
  }

  /// A game deleted, or read again from scratch.
  public func forget(_ id: UUID) {
    guard entries.removeValue(forKey: id) != nil else { return }
    save()
  }

  private func save() {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys]
    if entries.isEmpty { try? FileManager.default.removeItem(at: url); return }
    try? e.encode(entries).write(to: url, options: .atomic)
  }
}

extension GameStore {
  /// Keeps a game file opened from elsewhere, already read (off the main actor, by
  /// `BackgroundReader`), as a finished game of its own.
  /// `throwingWoodTag`: the Throwing Wood game this is the sheet of, when it came from the
  /// account.
  public func keep(fileText text: String, named name: String, read: GameRead, throwingWoodTag: String? = nil) throws
    -> Game
  {
    var game = Self.game(from: read, origin: .file(name))
    game.throwingWoodTag = throwingWoodTag
    try writeFile(text, for: game.id)
    try save(game)
    return game
  }

  /// The game kept for a Throwing Wood game's sheet, if it was fetched before.
  public func game(throwingWoodTag tag: String) -> Game? {
    guard let tag = Tag.read(tag) else { return nil }
    return games().first { $0.throwingWoodTag == tag }
  }
}
