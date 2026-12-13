import Foundation
import Notation
import Testing

@testable import PitchsideModel

// Pitchside 1.1.0's Throwing Wood account: the api client against a fake network, the
// account model against a fake service, and the rule that Throwing Wood games stay out
// of real-game stats. Nothing here reaches the network.

let twSheet = """
  [Notation "2"]
  [Event "Throwing Wood"]
  [Surface "Grass"]
  [Rules "U.S. Championship 4.0, 2-4-6"]
  [Team A "Mossy Stakes"]
  [Team A Players "Wren (wren), Tomas (tomas)"]
  [Team B "Crooked Crowns"]
  [Team B Players "Ivo (ivo)"]
  [First "Team A"]
  [Scored by "Throwing Wood 3.0.5"]

  1. wren:B tomas:-
  2. ivo:1I ivo:F ivo:B ivo:- ivo:-
  3. wren:2I wren:2F tomas:B wren:B tomas:B wren:B wren:K
  """

let grassSheet = twSheet.replacingOccurrences(of: "[Event \"Throwing Wood\"]\n", with: "")
  .replacingOccurrences(of: "Throwing Wood 3.0.5", with: "Kubb: Pitchside 1.0.1")

/// A network that answers from a list and remembers every request.
final class FakeNetwork: @unchecked Sendable {
  struct Answer {
    var status: Int
    var body: String
    var setCookie: String? = nil
  }
  var answers: [String: Answer] = [:]
  var requests: [URLRequest] = []
  var offline = false

  func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
    requests.append(request)
    if offline { throw URLError(.notConnectedToInternet) }
    let path = request.url!.path.replacingOccurrences(of: "/api/", with: "")
    let a = answers[path] ?? Answer(status: 404, body: "{\"error\":\"not-found\"}")
    var headers = ["Content-Type": "application/json"]
    if let c = a.setCookie { headers["Set-Cookie"] = c }
    let response = HTTPURLResponse(url: request.url!, statusCode: a.status, httpVersion: nil, headerFields: headers)!
    return (Data(a.body.utf8), response)
  }
}

let accountJSON = """
  {"account":{"id":"abcdefghijklmnop","tag":"#K7QM3RXT","email":"kai@example.com","newsletter":false,\
  "card":{"name":"Kai","king":"day","city":null},"created":1}}
  """

@MainActor @Suite struct ThrowingWoodClientTests {
  func client(_ net: FakeNetwork, _ session: MemorySession = MemorySession()) -> ThrowingWoodClient {
    ThrowingWoodClient(appVersion: "1.1.0", session: session, fetch: { try await net.fetch($0) })
  }

  @Test func signingInAsksForPitchsidesOwnSlotAndKeepsTheCookie() async throws {
    let net = FakeNetwork()
    net.answers["account/start"] = .init(status: 202, body: "{\"sent\":true}")
    net.answers["account/verify"] = .init(
      status: 200, body: accountJSON.replacingOccurrences(of: "}}", with: "},\"made\":false}"),
      setCookie: "__Host-tw_session=abc.def123456; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=7776000")
    let session = MemorySession()
    let api = client(net, session)
    try await api.start(email: " kai@example.com ")
    let account = try await api.verify(email: "kai@example.com", code: "123 456")
    #expect(account == ThrowingWoodAccount(id: "abcdefghijklmnop", tag: "#K7QM3RXT", email: "kai@example.com", name: "Kai"))
    #expect(session.kept?.value == "abc.def123456")
    let start = try JSONSerialization.jsonObject(with: net.requests[0].httpBody!) as! [String: Any]
    #expect(start["email"] as? String == "kai@example.com")
    #expect(start["newsletter"] as? Bool == false)
    let verify = try JSONSerialization.jsonObject(with: net.requests[1].httpBody!) as! [String: Any]
    #expect(verify["app"] as? String == "pitchside")
    #expect(verify["code"] as? String == "123456")
    // An app sends no Origin (the api then asks for no Turnstile), and no cookie before it has one.
    for r in net.requests {
      #expect(r.value(forHTTPHeaderField: "Origin") == nil)
      #expect(r.value(forHTTPHeaderField: "Cookie") == nil)
    }
    #expect(net.requests[0].url?.absoluteString == "https://play.throwingwood.com/api/account/start")
  }

  @Test func theCookieGoesOnLaterCalls() async throws {
    let net = FakeNetwork()
    net.answers["account"] = .init(status: 200, body: accountJSON)
    let session = MemorySession()
    session.kept = ("__Host-tw_session", "abc.def123456")
    let me = try await client(net, session).me()
    #expect(me?.name == "Kai")
    #expect(net.requests[0].value(forHTTPHeaderField: "Cookie") == "__Host-tw_session=abc.def123456")
  }

  @Test func any401SignsOut() async throws {
    let net = FakeNetwork()
    net.answers["account/games"] = .init(status: 401, body: "{\"error\":\"signed-out\",\"message\":\"\"}")
    net.answers["account"] = .init(status: 401, body: "")
    let session = MemorySession()
    session.kept = ("__Host-tw_session", "abc.def123456")
    let api = client(net, session)
    await #expect(throws: ThrowingWoodError.signedOut) { try await api.games(cursor: nil) }
    #expect(session.kept == nil)
    session.kept = ("__Host-tw_session", "abc.def123456")
    #expect(try await api.me() == nil)
    #expect(session.kept == nil)
  }

  @Test func refusalsAndFailuresKeepTheirCodes() async throws {
    let net = FakeNetwork()
    net.answers["account/verify"] = .init(status: 400, body: "{\"error\":\"bad-code\"}")
    net.answers["account/start"] = .init(status: 429, body: "<html>busy</html>")
    let api = client(net)
    await #expect(throws: ThrowingWoodError("bad-code")) { _ = try await api.verify(email: "a@b.co", code: "111111") }
    await #expect(throws: ThrowingWoodError("slow-down")) { try await api.start(email: "a@b.co") }
    net.offline = true
    await #expect(throws: ThrowingWoodError("offline")) { try await api.start(email: "a@b.co") }
  }

  @Test func gamesAreReadAsTheApiWritesThem() async throws {
    let net = FakeNetwork()
    net.answers["account/games"] = .init(
      status: 200,
      body: """
        {"games":[
         {"tag":"#AAAA2222","at":1765500000000,"kind":"pitch","won":true,
          "pitch":{"tag":"#BBBB3333","name":"Lakeside","scene":"day","code":null,"faded":false},
          "with":[{"name":"Jo","king":"day","tag":"#CCCC4444","bot":null,"gone":false}],
          "vs":[{"name":"Club Bot","bot":"club"},{"name":null,"tag":"#DDDD5555","gone":true}]},
         {"tag":"#EEEE6666","at":1765400000000,"kind":"device","won":false,"pitch":null,"with":[],
          "vs":[{"name":"Pro Bot","bot":"pro"}]},
         {"tag":null,"at":1765300000000,"kind":"watched","won":true,"pitch":null,"with":[],
          "vs":[{"name":"Ana"},{"name":"Lukas"}],"split":1},
         {"at":"bad","kind":"pitch"}
        ],"next":"c2"}
        """)
    let session = MemorySession()
    session.kept = ("__Host-tw_session", "abc.def123456")
    let page = try await client(net, session).games(cursor: "c1")
    #expect(net.requests[0].url?.query == "cursor=c1")
    #expect(page.next == "c2")
    #expect(page.games.count == 3)
    #expect(page.games[0].place == "Lakeside")
    #expect(page.games[0].line == "Won with Jo vs Club Bot, #DDDD5555")
    #expect(page.games[1].place == "Backyard")
    #expect(page.games[1].line == "Lost vs Pro Bot")
    #expect(page.games[2].won == nil)
    #expect(page.games[2].line == "Watched Ana vs Lukas")
  }

  @Test func aSheetIsAskedForByItsTag() async throws {
    let net = FakeNetwork()
    net.answers["account/sheet"] = .init(
      status: 200, body: try String(decoding: JSONSerialization.data(withJSONObject: ["tag": "#AAAA2222", "name": "g.txt", "text": twSheet]), as: UTF8.self))
    let session = MemorySession()
    session.kept = ("__Host-tw_session", "abc.def123456")
    let api = client(net, session)
    let sheet = try await api.sheet(game: "#aaaa2222")
    #expect(net.requests[0].url?.query == "game=AAAA2222")
    #expect(sheet.text == twSheet)
    net.answers["account/sheet"] = .init(status: 404, body: "{\"error\":\"no-sheet\"}")
    await #expect(throws: ThrowingWoodError("no-sheet")) { _ = try await api.sheet(game: "#AAAA2222") }
  }

  @Test func cookiesAreReadByName() {
    #expect(SessionCookie.change("__Host-tw_session=; Path=/; Max-Age=0") == .cleared)
    #expect(SessionCookie.change("x__Host-tw_session=abcdefghij; Path=/") == nil)
    #expect(SessionCookie.change("a=b, __Host-tw_session=id.token1234; Path=/") == .set(name: "__Host-tw_session", value: "id.token1234"))
  }
}

/// The api, faked.
@MainActor final class FakeService: ThrowingWoodService {
  var kept = false
  var account = ThrowingWoodAccount(id: "abcdefghijklmnop", tag: "#K7QM3RXT", email: "kai@example.com", name: "Kai")
  var pages: [String?: ThrowingWoodGamesPage] = [:]
  var sheets: [String: Result<ThrowingWoodSheet, ThrowingWoodError>] = [:]
  var sheetAsks = 0
  var failList: ThrowingWoodError?
  var holdsSession: Bool { kept }
  func start(email: String) async throws {}
  func verify(email: String, code: String) async throws -> ThrowingWoodAccount {
    guard code == "123456" else { throw ThrowingWoodError("bad-code") }
    kept = true
    return account
  }
  func me() async throws -> ThrowingWoodAccount? { kept ? account : nil }
  func signOut() async { kept = false }
  func games(cursor: String?) async throws -> ThrowingWoodGamesPage {
    if let failList { kept = failList == .signedOut ? false : kept; throw failList }
    return pages[cursor] ?? ThrowingWoodGamesPage(games: [], next: nil)
  }
  func sheet(game tag: String) async throws -> ThrowingWoodSheet {
    sheetAsks += 1
    return try (sheets[tag] ?? .failure(ThrowingWoodError("no-game"))).get()
  }
}

@MainActor @Suite struct ThrowingWoodAccountTests {
  let now = Date(timeIntervalSince1970: 1_765_500_000)

  func row(_ tag: String?, daysAgo: Double = 1) -> ThrowingWoodGame {
    ThrowingWoodGame(tag: tag, at: now.addingTimeInterval(-daysAgo * 86_400), kind: .device, won: true)
  }

  @Test func signInSignOut() async throws {
    let fake = FakeService()
    let model = ThrowingWoodAccountModel(service: fake)
    #expect(model.phase == .signedOut)
    await model.sendCode(to: "not an address")
    #expect(model.problem != nil)
    await model.sendCode(to: "kai@example.com")
    #expect(model.phase == .codeSent(email: "kai@example.com"))
    await model.verify(code: "000000")
    #expect(model.problem == ThrowingWoodError("bad-code").words)
    await model.verify(code: "123456")
    #expect(model.account?.name == "Kai")
    await model.signOut()
    #expect(model.phase == .signedOut)
    #expect(!fake.kept)
  }

  @Test func theListPagesAndASignOutOnTheServerShowsSignedOut() async throws {
    let fake = FakeService()
    fake.kept = true
    fake.pages[nil] = ThrowingWoodGamesPage(games: [row("#AAAA2222")], next: "c2")
    fake.pages["c2"] = ThrowingWoodGamesPage(games: [row("#BBBB3333", daysAgo: 2)], next: nil)
    let model = ThrowingWoodAccountModel(service: fake, now: { now })
    await model.check()
    await model.refresh()
    await model.loadMore()
    #expect(model.games.map(\.tag) == ["#AAAA2222", "#BBBB3333"])
    #expect(model.next == nil)
    fake.failList = .signedOut
    await model.refresh()
    #expect(model.phase == .signedOut)
    #expect(model.games.isEmpty)
  }

  @Test func aSheetIsFetchedOnceAndKeptAsAThrowingWoodGame() async throws {
    let store = try scratch()
    let fake = FakeService()
    fake.kept = true
    fake.sheets["#AAAA2222"] = .success(ThrowingWoodSheet(tag: "#AAAA2222", name: "", text: twSheet))
    let model = ThrowingWoodAccountModel(service: fake, now: { now })
    await model.check()
    let game = try #require(try await model.sheet(row("#AAAA2222"), store: store))
    #expect(game.throwingWoodTag == "#AAAA2222")
    #expect(game.isThrowingWood && game.isImported)
    #expect(game.origin == .file("Throwing Wood AAAA2222.txt"))
    #expect(store.fileText(game.id) == twSheet)
    // Opened again (offline too): the copy on this phone, nothing asked.
    let again = try await model.sheet(row("#AAAA2222"), store: store)
    #expect(again?.id == game.id)
    #expect(fake.sheetAsks == 1)
    #expect(model.noSheet(row("#AAAA2222", daysAgo: 400), store: store) == nil)
  }

  @Test func rowsWithoutASheetSayWhy() async throws {
    let store = try scratch()
    let fake = FakeService()
    fake.kept = true
    fake.sheets["#AAAA2222"] = .failure(ThrowingWoodError("no-sheet"))
    let model = ThrowingWoodAccountModel(service: fake, now: { now })
    await model.check()
    #expect(model.noSheet(row("#AAAA2222"), store: store) == nil)
    #expect(try await model.sheet(row("#AAAA2222"), store: store) == nil)
    #expect(model.noSheet(row("#AAAA2222"), store: store) == "No score sheet for this game.")
    #expect(model.noSheet(row("#BBBB3333", daysAgo: 400), store: store) == "Over a year old: no score sheet.")
    #expect(model.noSheet(row(nil), store: store) == "No score sheet for this game.")
    #expect(store.games().isEmpty)
  }
}

@Suite struct ThrowingWoodStatsTests {
  @Test func throwingWoodGamesStayOutOfRealGamesAndTotals() throws {
    let store = try scratch()
    let reader = try NotationReader()
    let wren = try store.save(name: "Wren")
    // A Throwing Wood file opened from the share sheet (1.0's way), a fetched one, and a
    // file from grass.
    var shared = try store.open(fileText: twSheet, named: "tw.txt", reader: reader)
    var fetched = try store.keep(fileText: twSheet, named: "f.txt", read: try reader.read(twSheet), throwingWoodTag: "#AAAA2222")
    var grass = try store.open(fileText: grassSheet, named: "g.txt", reader: reader)
    for g in [shared, fetched, grass] { #expect(g.isImported) }
    #expect(shared.isThrowingWood)
    #expect(fetched.isThrowingWood)
    #expect(!grass.isThrowingWood)
    shared.playerKeys = ["wren": wren.key]
    fetched.playerKeys = ["wren": wren.key]
    grass.playerKeys = ["wren": wren.key]
    let games = [shared, fetched, grass]
    #expect(games.realGames.map(\.id) == [grass.id])
    #expect(Set(games.throwingWoodGames.map(\.id)) == [shared.id, fetched.id])
    let totals = NameTotals.across(
      [(shared, try reader.read(twSheet)), (fetched, try reader.read(twSheet)), (grass, try reader.read(grassSheet))])
    #expect(totals[wren.key]?.games == 1)
    // Games scored here are never Throwing Wood games, whatever their event says.
    var scored = try sampleGame(store)
    scored.event = "Throwing Wood"
    #expect(!scored.isThrowingWood)
    #expect(store.game(throwingWoodTag: "aaaa2222")?.id == fetched.id)
  }
}
