import Foundation

#if canImport(UIKit)
  import UIKit
#endif

// Anonymous counts of screens and actions, sent to Tinylytics App analytics (the owner,
// 2026-12-02: "I want to adopt app analytics on throwing wood", with a collector for
// Pitchside). docs/ANALYTICS.md is the one list of what is counted and the rules; the
// collector's contract is https://tinylytics.app/docs/analytics/app-analytics.
//
// - Only names from the two fixed lists below can be counted: there is no way to count a
//   string, so a team or player name, an event or place, a score, a note or a file name
//   can never be sent. Scoring stays on the phone: no game, event or throw is sent.
// - Counts add up in memory and go at most every few minutes, and when the app resigns or
//   goes to the background: one POST of JSON, fire and forget, off the main thread, a
//   short timeout, failures ignored. Counts not sent are dropped, never kept or retried.
// - Each request says the platform ("iOS": Pitchside is an iPhone app), the marketing
//   version and a random key made once per UTC day and held in memory only (Tinylytics'
//   daily active count), never derived from or stored beside anything about a person.
// - Nothing is sent from a Debug build, a simulator, a test run or the kit's own Mac
//   build: Release builds on devices only (`CountGate`).

/// One thing counted: a screen shown or an action taken, named only from the fixed lists.
public enum Counted: Hashable, Sendable {
  case screen(CountedScreen)
  case action(CountedAction)

  /// The collector's `kind`.
  public var kind: String {
    switch self {
    case .screen: "screen"
    case .action: "action"
    }
  }
  /// The collector's `name`: a list member's fixed text, never anything else.
  public var name: String {
    switch self {
    case .screen(let s): s.rawValue
    case .action(let a): a.rawValue
    }
  }
}

/// The screens counted (docs/ANALYTICS.md): the three tabs and the live scorer.
public enum CountedScreen: String, CaseIterable, Sendable {
  case games = "/games"
  case roster = "/roster"
  case stats = "/stats"
  case scorer = "/scorer"
}

/// The actions counted (docs/ANALYTICS.md).
public enum CountedAction: String, CaseIterable, Sendable {
  case gameStarted = "game_started"
  case gameFinished = "game_finished"
  case gameShared = "game_shared"
  case fileImported = "file_imported"
  case pdfExported = "pdf_exported"
}

/// The platform a request names. Pitchside is an iPhone app: always "iOS".
public enum CountPlatform: String, CaseIterable, Sendable {
  case iOS = "iOS"
  public static let current = CountPlatform.iOS
}

/// Whether this process may send counts: a Release build on a device, and not a test run.
public enum CountGate {
  /// Decided when the kit is compiled: never in a Debug build, a simulator build or the
  /// kit's own Mac build (its tests).
  public static let compiled: Bool = {
    #if DEBUG || targetEnvironment(simulator) || os(macOS)
      return false
    #else
      return true
    #endif
  }()

  /// Decided when the app runs: a test run (XCTest's environment or classes loaded, a UI
  /// test's runner) or a simulator's process never sends, whatever was compiled.
  public static func running(environment: [String: String], loaded: (String) -> Bool) -> Bool {
    if environment.keys.contains(where: { $0.hasPrefix("XCTest") }) { return false }
    if environment["SIMULATOR_UDID"] != nil || environment["SIMULATOR_DEVICE_NAME"] != nil { return false }
    if loaded("XCTestCase") || loaded("XCUIApplication") { return false }
    return true
  }

  /// Both: compiled to send and running where it may.
  public static func allows(compiled: Bool, environment: [String: String], loaded: (String) -> Bool) -> Bool {
    compiled && running(environment: environment, loaded: loaded)
  }

  /// This process.
  public static var here: Bool {
    allows(
      compiled: compiled, environment: ProcessInfo.processInfo.environment,
      loaded: { NSClassFromString($0) != nil })
  }
}

/// Adds up counts in memory and sends them now and then (docs/ANALYTICS.md).
@MainActor public final class AppCounter {
  /// Pitchside's collector (a public site uid, not a secret).
  public static let collector = URL(string: "https://tinylytics.app/collector/app/JjLmpnPefCWpGYduLSST")!
  /// The app's one counter.
  public static let shared = AppCounter()
  /// Counts go at most this often, besides when the app resigns or goes to the background.
  public static let flushEvery: TimeInterval = 180
  /// The collector's limits: 100 events a request, 32 KB a body. A body is kept well under.
  public static let maxEvents = 100
  public static let maxBytes = 16 * 1024
  /// The collector clamps a count to this.
  public static let maxCount = 10_000

  public let enabled: Bool
  public let platform: CountPlatform
  public let appVersion: String
  private let collector: URL
  private let now: () -> Date
  private let send: @Sendable (URLRequest) async -> Void
  private var counts: [Counted: Int] = [:]
  private var lastFlush: Date
  /// The daily key and the UTC day it is for, in memory only.
  private var daily: (day: String, key: String)?
  private var observing = false

  /// The app's counter: on only where `CountGate` allows, with the bundle's marketing
  /// version (CFBundleShortVersionString, never the build number or the engine's).
  public convenience init() {
    self.init(
      enabled: CountGate.here, platform: .current,
      appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
      collector: Self.collector, now: Date.init, send: Self.post)
  }

  public init(
    enabled: Bool, platform: CountPlatform, appVersion: String, collector: URL,
    now: @escaping () -> Date, send: @escaping @Sendable (URLRequest) async -> Void
  ) {
    self.enabled = enabled
    self.platform = platform
    self.appVersion = String(appVersion.prefix(40))
    self.collector = collector
    self.now = now
    self.send = send
    lastFlush = now()
  }

  /// One more of `counted`. Sends what has added up when `flushEvery` has passed.
  public func count(_ counted: Counted) {
    guard enabled else { return }
    observeLifecycle()
    counts[counted, default: 0] += 1
    if now().timeIntervalSince(lastFlush) >= Self.flushEvery { flush() }
  }

  /// What has added up, as the collector's events, in a fixed order.
  var pending: [(kind: String, name: String, count: Int)] {
    counts.map { ($0.key.kind, $0.key.name, min($0.value, Self.maxCount)) }
      .sorted { ($0.kind, $0.name) < ($1.kind, $1.name) }
  }

  /// Sends what has added up, in requests of at most `maxEvents` events, and forgets it
  /// whether or not it arrives. Returns the requests handed to `send` (for the tests).
  @discardableResult public func flush() -> [URLRequest] {
    lastFlush = now()
    let events = pending
    counts = [:]
    guard enabled, !events.isEmpty else { return [] }
    let requests = Self.requests(
      events: events, platform: platform, appVersion: appVersion, key: clientKey(), collector: collector)
    let send = send
    for request in requests {
      Task.detached(priority: .utility) { await send(request) }
    }
    return requests
  }

  /// A random key made once per UTC day and replaced at UTC midnight, held in memory only.
  func clientKey() -> String {
    let day = Self.utcDay(now())
    if let daily, daily.day == day { return daily.key }
    let key = UUID().uuidString
    daily = (day, key)
    return key
  }

  static func utcDay(_ date: Date) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let c = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
  }

  /// The POSTs for `events`: at most `maxEvents` events each, a body over `maxBytes` dropped.
  static func requests(
    events: [(kind: String, name: String, count: Int)], platform: CountPlatform, appVersion: String,
    key: String, collector: URL
  ) -> [URLRequest] {
    var requests: [URLRequest] = []
    var start = 0
    while start < events.count {
      let part = Array(events[start..<min(start + maxEvents, events.count)])
      start += maxEvents
      guard let body = body(platform: platform, appVersion: appVersion, key: key, events: part),
        body.count <= maxBytes
      else { continue }
      var request = URLRequest(url: collector, timeoutInterval: 10)
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpShouldHandleCookies = false
      request.httpBody = body
      requests.append(request)
    }
    return requests
  }

  static func body(
    platform: CountPlatform, appVersion: String, key: String, events: [(kind: String, name: String, count: Int)]
  ) -> Data? {
    struct Event: Encodable {
      let kind, name: String
      let count: Int
    }
    struct Body: Encodable {
      let platform, app_version, client_key: String
      let events: [Event]
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try? encoder.encode(
      Body(
        platform: platform.rawValue, app_version: appVersion, client_key: key,
        events: events.map { Event(kind: $0.kind, name: $0.name, count: $0.count) }))
  }

  /// Sends when the app resigns or goes to the background (once, on the first count).
  private func observeLifecycle() {
    guard !observing else { return }
    observing = true
    #if canImport(UIKit)
      for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { _ = self?.flush() }
        }
      }
    #endif
  }

  /// No cookies, no cache, a short timeout, and the answer (202) never read.
  nonisolated static let session: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = 10
    c.timeoutIntervalForResource = 15
    c.httpShouldSetCookies = false
    c.httpCookieAcceptPolicy = .never
    c.urlCache = nil
    c.waitsForConnectivity = false
    return URLSession(configuration: c)
  }()
  nonisolated static let post: @Sendable (URLRequest) async -> Void = { request in
    _ = try? await session.data(for: request)
  }
}
