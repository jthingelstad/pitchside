import Foundation
import Security

// A Throwing Wood account in Pitchside (1.1.0; Jamie, 2026-12-12). Signed in, Pitchside
// lists the account's Throwing Wood games and opens each one's score sheet. It reads only:
// nothing scored in Pitchside is sent.
//
// The calls are the Throwing Wood api's (kubb.thingelstad.xyz backend/api/API.md
// "Accounts", "Signing in", "The session", "Your games"), the same the Throwing Wood
// iPhone app makes (throwingwood-ios KubbPitch/Account.swift, YourGames.swift), plus
// `account/sheet`. Pitchside signs in with `app: "pitchside"`, so it has its own session
// slot and signing in here does not sign the phone's Throwing Wood app out.
//
// The session is the api's cookie. URLSession never keeps it: each answer's Set-Cookie is
// read by hand, the value kept in the Keychain (this device only), and sent as a Cookie
// header on these calls alone. It is never logged.

/// The api's address. The same api as the Throwing Wood apps, on the game's host.
public enum ThrowingWoodHost {
  public static let api = URL(string: "https://play.throwingwood.com/api/")!
}

/// A refusal or failure, by the api's code (`bad-email`, `bad-code`, `expired`,
/// `slow-down`, `unavailable`, `signed-out`, `no-sheet`, `no-game`) or the network's
/// (`offline`, `failed`).
public struct ThrowingWoodError: Error, Equatable, Sendable, CustomStringConvertible {
  public let code: String
  public init(_ code: String) { self.code = code }
  public var description: String { code }

  public static let signedOut = ThrowingWoodError("signed-out")

  /// What the screen says.
  public var words: String {
    switch code {
    case "bad-email": "That does not look like an email address."
    case "bad-code": "That code is not right. Check the email and try again."
    case "expired": "That code has run out. Send a new one."
    case "slow-down": "Too many tries. Wait a few minutes and try again."
    case "signed-out": "You are signed out."
    case "no-sheet", "no-game": "This game has no score sheet to open."
    case "unavailable", "accounts-off": "Throwing Wood is busy right now. Try again later."
    case "offline": "Could not reach Throwing Wood. Check the connection and try again."
    default: "Something went wrong. Try again in a moment."
    }
  }
}

/// `account`: `{ id, tag, email, newsletter, card, created }`. Only what Pitchside shows.
public struct ThrowingWoodAccount: Equatable, Sendable {
  public let id: String
  public let tag: String?
  public let email: String
  /// The player card's name, nil until the account has a card.
  public let name: String?

  public init(id: String, tag: String?, email: String, name: String?) {
    (self.id, self.tag, self.email, self.name) = (id, tag, email, name)
  }
}

/// One row of `account/games`.
public struct ThrowingWoodGame: Equatable, Sendable, Identifiable {
  public enum Kind: String, Sendable { case pitch, device, watched }
  public struct Player: Equatable, Sendable {
    public let name: String?
    public let tag: String?
    /// A bot's level ("Club"), nil for a person.
    public let bot: String?
    /// A deleted account, shown by the tag it had.
    public let gone: Bool
    public init(name: String?, tag: String? = nil, bot: String? = nil, gone: Bool = false) {
      (self.name, self.tag, self.bot, self.gone) = (name, tag, bot, gone)
    }
    /// How a row names them.
    public var shown: String { (gone ? tag : name) ?? tag ?? "Guest" }
  }

  /// The game's tag: what its sheet is asked for by. A row without one has no sheet.
  public let tag: String?
  /// When it ended.
  public let at: Date
  public let kind: Kind
  /// Once the result is checked; nil for a game watched.
  public let won: Bool?
  /// The pitch's name (or a Quick Pitch's tag), nil for a game on one device.
  public let pitch: String?
  public let with: [Player]
  public let vs: [Player]
  /// For a game watched: how many of `vs` are side A.
  public let split: Int?
  public var id: String { "\(tag ?? "")-\(at.timeIntervalSince1970)" }

  public init(
    tag: String?, at: Date, kind: Kind, won: Bool? = nil, pitch: String? = nil, with: [Player] = [],
    vs: [Player] = [], split: Int? = nil
  ) {
    (self.tag, self.at, self.kind, self.won, self.pitch, self.with, self.vs, self.split) =
      (tag, at, kind, won, pitch, with, vs, split)
  }

  /// "Backyard" for a game on one device, else the pitch's name.
  public var place: String { pitch ?? (kind == .device ? "Backyard" : "A pitch") }

  /// "Won with Kai vs Jo, Noor", "Lost vs Sam", "Watched Ana vs Lukas".
  public var line: String {
    if kind == .watched {
      let names = vs.map(\.shown)
      let half = split.flatMap { (0...names.count).contains($0) ? $0 : nil } ?? (names.count + 1) / 2
      guard !names.isEmpty else { return "Watched" }
      return "Watched \(names[..<half].joined(separator: ", ")) vs \(names[half...].joined(separator: ", "))"
    }
    var words = won == true ? "Won" : won == false ? "Lost" : "Played"
    if !with.isEmpty { words += " with " + with.map(\.shown).joined(separator: ", ") }
    if !vs.isEmpty { words += " vs " + vs.map(\.shown).joined(separator: ", ") }
    return words
  }

  /// Replays (and so sheets) are kept for a year: an older game is a row only.
  public static let sheetsKept: TimeInterval = 365 * 24 * 60 * 60

  /// Why this row cannot open a sheet, before asking: no tag, or older than a year.
  public func noSheet(now: Date = .now) -> String? {
    if Tag.code(tag) == nil { return "No score sheet for this game." }
    if now.timeIntervalSince(at) > Self.sheetsKept { return "Over a year old: no score sheet." }
    return nil
  }
}

/// A page of `account/games`: 20, newest first, and the cursor for the next.
public struct ThrowingWoodGamesPage: Equatable, Sendable {
  public let games: [ThrowingWoodGame]
  public let next: String?
  public init(games: [ThrowingWoodGame], next: String?) { (self.games, self.next) = (games, next) }
}

/// `account/sheet`: the game's Planet Kubb Notation file.
public struct ThrowingWoodSheet: Equatable, Sendable {
  public let tag: String
  public let name: String
  public let text: String
  public init(tag: String, name: String, text: String) { (self.tag, self.name, self.text) = (tag, name, text) }
}

/// A tag: `#` and 8 characters of the tags' alphabet (API.md "Tags").
public enum Tag {
  public static let alphabet = "23456789ABCDEFGHJKMNPQRSTVWXYZ"
  /// "#K7QM3RXT" from the tag with or without `#`, in any case; nil for anything else.
  public static func read(_ text: String?) -> String? {
    guard var t = text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
    if t.hasPrefix("#") { t.removeFirst() }
    t = t.uppercased()
    guard t.count == 8, t.allSatisfy({ $0.isASCII && alphabet.contains($0) }) else { return nil }
    return "#" + t
  }
  /// "K7QM3RXT": the 8 characters, as a call carries them.
  public static func code(_ tag: String?) -> String? { read(tag).map { String($0.dropFirst()) } }
}

/// What the account screens and the Throwing Wood section need from the api. The app uses
/// `ThrowingWoodClient`; the tests and the demo use a fake.
@MainActor public protocol ThrowingWoodService: AnyObject {
  /// A session is kept on this phone (it may have ended on the server: `me()` says).
  var holdsSession: Bool { get }
  /// `POST account/start`: mails a six-digit code.
  func start(email: String) async throws
  /// `POST account/verify`: signs in and keeps the session.
  func verify(email: String, code: String) async throws -> ThrowingWoodAccount
  /// `GET account`; nil when signed out.
  func me() async throws -> ThrowingWoodAccount?
  /// `POST account/signout`. The kept session goes whatever the answer.
  func signOut() async
  /// `GET account/games`.
  func games(cursor: String?) async throws -> ThrowingWoodGamesPage
  /// `GET account/sheet`.
  func sheet(game tag: String) async throws -> ThrowingWoodSheet
}

// MARK: - Input

/// What a person types, checked before sending; the api checks again.
public enum AccountInput {
  /// A name, an at sign, a domain with a dot, no spaces, at most 254 characters.
  public static func validEmail(_ text: String) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.count <= 254 && t.wholeMatch(of: /[^\s@]{1,64}@[^\s@]+\.[^\s@.]{2,}/) != nil
  }
  /// The code without the spaces and dashes typed between its digits.
  public static func cleanCode(_ text: String) -> String { text.filter { $0 != " " && $0 != "-" } }
  /// Six digits.
  public static func validCode(_ text: String) -> Bool { cleanCode(text).wholeMatch(of: /[0-9]{6}/) != nil }
}

// MARK: - The session

/// Where the phone keeps its sign-in: the cookie's name and value.
@MainActor public protocol SessionStore: AnyObject {
  func load() -> (name: String, value: String)?
  func save(name: String, value: String)
  func clear()
}

/// The session in the Keychain, this device only, after its first unlock.
@MainActor public final class KeychainSession: SessionStore {
  let service: String
  public init(service: String = "com.throwingwood.pitchside.account") { self.service = service }
  private var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: "session",
    ]
  }
  public func load() -> (name: String, value: String)? {
    var q = query
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var out: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
    return SessionCookie.decode(String(decoding: data, as: UTF8.self))
  }
  public func save(name: String, value: String) {
    let data = Data("\(name)=\(value)".utf8)
    let found = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    guard found == errSecItemNotFound else { return }
    var add = query
    add[kSecValueData as String] = data
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    SecItemAdd(add as CFDictionary, nil)
  }
  public func clear() { SecItemDelete(query as CFDictionary) }
}

/// The session in memory (tests, the demo).
@MainActor public final class MemorySession: SessionStore {
  public var kept: (name: String, value: String)?
  public init() {}
  public func load() -> (name: String, value: String)? { kept }
  public func save(name: String, value: String) { kept = (name, value) }
  public func clear() { kept = nil }
}

/// The api's session cookie in a Set-Cookie header (throwingwood-ios `AccountCookie`).
public enum SessionCookie {
  public static let names = ["__Host-tw_session", "tw_session"]

  public enum Change: Equatable, Sendable {
    case set(name: String, value: String)
    case cleared
  }

  /// What one answer says about the session, or nil when it says nothing.
  public static func change(_ header: String?) -> Change? {
    guard let header else { return nil }
    for name in names {
      guard let start = header.range(of: name + "=") else { continue }
      if start.lowerBound > header.startIndex {
        let before = header[header.index(before: start.lowerBound)]
        guard before == "," || before == " " || before == ";" else { continue }
      }
      let rest = header[start.upperBound...]
      let value = String(rest.prefix { $0 != ";" && $0 != "," }).trimmingCharacters(in: .whitespaces)
      let attributes = rest.split(separator: ";").dropFirst().prefix(6).map {
        $0.trimmingCharacters(in: .whitespaces).lowercased()
      }
      if value.isEmpty || attributes.contains("max-age=0") { return .cleared }
      guard value.wholeMatch(of: /[A-Za-z0-9._~+\/=-]{8,512}/) != nil else { return nil }
      return .set(name: name, value: value)
    }
    return nil
  }

  static func decode(_ text: String) -> (name: String, value: String)? {
    guard let eq = text.firstIndex(of: "=") else { return nil }
    let name = String(text[..<eq])
    let value = String(text[text.index(after: eq)...])
    guard names.contains(name), !value.isEmpty else { return nil }
    return (name, value)
  }
}

// MARK: - The client

/// The api over HTTPS. No `Origin` header: the api takes a request without one as an
/// app's (no Turnstile).
@MainActor public final class ThrowingWoodClient: ThrowingWoodService {
  public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)
  public let base: URL
  let appVersion: String
  let session: any SessionStore
  private let fetch: Fetch
  public var timeout: TimeInterval = 15

  public init(
    base: URL = ThrowingWoodHost.api, appVersion: String, session: any SessionStore, fetch: Fetch? = nil
  ) {
    self.base = base
    self.appVersion = appVersion
    self.session = session
    self.fetch =
      fetch ?? { request in
        // never URLSession's own cookie jar: the session is the Keychain's alone
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        return try await URLSession(configuration: config).data(for: request)
      }
  }

  public var holdsSession: Bool { session.load() != nil }
  private var cookie: String? { session.load().map { "\($0.name)=\($0.value)" } }

  func request(_ call: String, method: String = "GET", query: [URLQueryItem] = [], body: [String: Any]? = nil)
    -> URLRequest
  {
    var parts = URLComponents(url: base.appendingPathComponent(call), resolvingAgainstBaseURL: false)!
    if !query.isEmpty { parts.queryItems = query }
    var request = URLRequest(url: parts.url!)
    request.httpMethod = method
    request.timeoutInterval = timeout
    request.httpShouldHandleCookies = false
    request.setValue("Pitchside/\(appVersion) (ios)", forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }
    return request
  }

  /// One call: the session an answer sets or clears is kept; a refusal throws its code;
  /// any 401 forgets the session; a 204 is an empty object.
  func call(_ request: URLRequest) async throws -> [String: Any] {
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await fetch(request)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw ThrowingWoodError("offline")
    }
    // An answer to a request made under another sign-in never touches this one.
    guard request.value(forHTTPHeaderField: "Cookie") == cookie else { throw CancellationError() }
    let http = response as? HTTPURLResponse
    let status = http?.statusCode ?? 200
    switch SessionCookie.change(http?.value(forHTTPHeaderField: "Set-Cookie")) {
    case .set(let name, let value)?: session.save(name: name, value: value)
    case .cleared?: session.clear()
    case nil: break
    }
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    if status == 401 || object?["error"] as? String == "signed-out" {
      session.clear()
      throw ThrowingWoodError.signedOut
    }
    if let code = object?["error"] as? String { throw ThrowingWoodError(code) }
    guard (200..<300).contains(status) else {
      // A 429 or 503 from in front of the api carries no JSON of its own.
      throw ThrowingWoodError(status == 429 ? "slow-down" : status == 503 ? "unavailable" : "failed")
    }
    if data.isEmpty { return [:] }
    guard let object else { throw ThrowingWoodError("failed") }
    return object
  }

  public func start(email: String) async throws {
    let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
    _ = try await call(request("account/start", method: "POST", body: ["email": email, "newsletter": false]))
  }

  public func verify(email: String, code: String) async throws -> ThrowingWoodAccount {
    let body: [String: Any] = [
      "email": email.trimmingCharacters(in: .whitespacesAndNewlines), "code": AccountInput.cleanCode(code),
      "app": "pitchside",
    ]
    let reply = try await call(request("account/verify", method: "POST", body: body))
    guard let account = Self.account(reply["account"]) else { throw ThrowingWoodError("failed") }
    return account
  }

  public func me() async throws -> ThrowingWoodAccount? {
    guard holdsSession else { return nil }
    do {
      guard let account = Self.account(try await call(request("account"))["account"]) else {
        throw ThrowingWoodError("failed")
      }
      return account
    } catch let error as ThrowingWoodError where error == .signedOut {
      return nil
    }
  }

  public func signOut() async {
    let original = cookie
    _ = try? await call(request("account/signout", method: "POST", body: [:]))
    if cookie == original { session.clear() }
  }

  public func games(cursor: String?) async throws -> ThrowingWoodGamesPage {
    let query = cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? []
    return Self.page(try await call(request("account/games", query: query)))
  }

  public func sheet(game tag: String) async throws -> ThrowingWoodSheet {
    guard let code = Tag.code(tag) else { throw ThrowingWoodError("no-game") }
    let reply = try await call(request("account/sheet", query: [URLQueryItem(name: "game", value: code)]))
    guard let text = reply["text"] as? String, !text.isEmpty else { throw ThrowingWoodError("no-sheet") }
    return ThrowingWoodSheet(
      tag: Tag.read(reply["tag"] as? String) ?? Tag.read(tag) ?? tag, name: reply["name"] as? String ?? "", text: text)
  }

  // MARK: Reading answers

  static func account(_ value: Any?) -> ThrowingWoodAccount? {
    guard let a = value as? [String: Any], let id = a["id"] as? String, let email = a["email"] as? String else {
      return nil
    }
    let name = ((a["card"] as? [String: Any])?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    return ThrowingWoodAccount(id: id, tag: Tag.read(a["tag"] as? String), email: email, name: name)
  }

  static func page(_ reply: [String: Any]) -> ThrowingWoodGamesPage {
    let rows = (reply["games"] as? [Any] ?? []).compactMap(game)
    let next = (reply["next"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    return ThrowingWoodGamesPage(games: rows, next: next)
  }

  static func game(_ value: Any) -> ThrowingWoodGame? {
    guard let g = value as? [String: Any], let ms = (g["at"] as? NSNumber)?.doubleValue, ms > 0,
      let kind = (g["kind"] as? String).flatMap(ThrowingWoodGame.Kind.init(rawValue:))
    else { return nil }
    func text(_ v: Any?) -> String? { (v as? String).flatMap { $0.isEmpty || $0.count > 80 ? nil : $0 } }
    func players(_ key: String) -> [ThrowingWoodGame.Player] {
      (g[key] as? [Any] ?? []).prefix(12).compactMap { v in
        guard let p = v as? [String: Any] else { return nil }
        return .init(
          name: text(p["name"]), tag: Tag.read(p["tag"] as? String), bot: text(p["bot"]),
          gone: p["gone"] as? Bool == true)
      }
    }
    let pitch = (g["pitch"] as? [String: Any]).map { text($0["name"]) ?? Tag.read($0["tag"] as? String) ?? "A pitch" }
    return ThrowingWoodGame(
      tag: Tag.read(g["tag"] as? String), at: Date(timeIntervalSince1970: ms / 1000), kind: kind,
      won: kind == .watched ? nil : g["won"] as? Bool, pitch: pitch, with: players("with"), vs: players("vs"),
      split: (g["split"] as? NSNumber)?.intValue)
  }
}
