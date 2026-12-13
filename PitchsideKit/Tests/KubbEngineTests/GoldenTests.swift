import Foundation
import Testing

@testable import KubbEngine

// kubb-engine's golden matches, played here and compared hash by hash with the corpus
// its reference platform (wasmoon: Lua and musl's maths in WebAssembly) recorded, as
// throwingwood-ios's GoldenTests do. Equal hashes mean this phone's engine is the web's,
// bit for bit, so a game scored here can later be shown on the same engine.

struct Corpus: Decodable {
  /// The winner's record, or (engine 1.5.0's m27, a record-mode game played from its
  /// notation) only the winning side, as a string.
  struct Winner: Decodable, Equatable {
    let winner: String
    let turns: Int?
    let thrown: Int?
    let hits: Int?

    init(from decoder: Decoder) throws {
      if let side = try? decoder.singleValueContainer().decode(String.self) {
        (winner, turns, thrown, hits) = (side, nil, nil, nil)
        return
      }
      let c = try decoder.container(keyedBy: Keys.self)
      winner = try c.decode(String.self, forKey: .winner)
      turns = try c.decode(Int.self, forKey: .turns)
      thrown = try c.decode(Int.self, forKey: .thrown)
      hits = try c.decode(Int.self, forKey: .hits)
    }
    private enum Keys: String, CodingKey { case winner, turns, thrown, hits }
  }
  struct Action: Decodable, Equatable {
    let type: String
    let hash: String
  }
  struct Match: Decodable {
    let name: String
    let start: String
    let turns: Int
    let winner: Winner
    let actions: [Action]
  }
  let version: String
  let tune: String
  let matches: [Match]

  static let shared: Corpus = {
    let url = Bundle.module.url(forResource: "Fixtures/golden/hashes", withExtension: "json")!
    return try! JSONDecoder().decode(Corpus.self, from: Data(contentsOf: url))
  }()
}

struct MathProbe: Decodable {
  struct Probe: Decodable {
    let fn: String
    let args: [String]
    let bits: String
  }
  let probes: [Probe]
}

func drivingEngine() throws -> Engine {
  let engine = try Engine(
    directory: Engine.bundled(), appVersion: testAppVersion,
    extra: ["tests/golden/drive": fixture("golden/drive.lua"), "test/probe": fixture("probe.lua")])
  try engine.run(
    """
    import "tests/golden/drive"
    import "test/probe"
    function goldenMatch(i)
      local m = tw.golden.matches()[tonumber(i)]
      return tw.web.json.encode(tw.golden.play(m))
    end
    """, name: "=test")
  return engine
}

@Suite struct GoldenTests {
  @Test func corpusIsForTheVendoredEngine() throws {
    let engine = try Engine(appVersion: testAppVersion)
    // A release that moves no golden hash keeps an earlier release's corpus (v1.1.0
    // kept 1.0.0's): the same major version, no newer than the engine.
    let corpus = Corpus.shared.version.split(separator: ".").compactMap { Int($0) }
    let ours = engine.engineVersion.split(separator: ".").compactMap { Int($0) }
    #expect(corpus.count == 3 && ours.count == 3, "run scripts/vendor-engine.sh sync")
    #expect(corpus.first == ours.first, "run scripts/vendor-engine.sh sync")
    #expect(corpus.lexicographicallyPrecedes(ours) || corpus == ours, "run scripts/vendor-engine.sh sync")
    #expect(Corpus.shared.tune == Engine.tune)
    #expect(Corpus.shared.matches.count > 10)
  }

  /// The maths: arguments where Apple's libm and musl's differ in the last bit give the
  /// web's answers here.
  @Test func mathIsTheWebsMath() throws {
    let engine = try drivingEngine()
    let probe = try JSONDecoder().decode(MathProbe.self, from: Data(fixture("math-probe.json").utf8))
    let cases = probe.probes.map { [$0.fn] + $0.args }
    let text = try engine.callGlobal("mathProbe", String(decoding: JSONEncoder().encode(cases), as: UTF8.self))
    let got = try JSONDecoder().decode([String].self, from: Data(text.utf8))
    #expect(got.count == probe.probes.count)
    for (p, bits) in zip(probe.probes, got) {
      #expect(bits == p.bits, "\(p.fn)(\(p.args.joined(separator: ", ")))")
    }
  }

  /// Every match in the corpus: 32 at 3.0.5 (29 at 1.5.0, whose two Kid matches went with
  /// Kid rules in 2.1.1); m27-record-game is a record-mode game.
  @Test func theCorpusHasThirtyTwoMatches() { #expect(Corpus.shared.matches.count == 32) }

  @Test(arguments: 0..<32) func matchPlaysAsOnTheReference(_ index: Int) throws {
    let corpus = Corpus.shared
    let want = try #require(corpus.matches.indices.contains(index) ? corpus.matches[index] : nil)
    let engine = try drivingEngine()
    let text = try engine.callGlobal("goldenMatch", String(index + 1))
    struct Played: Decodable {
      let name: String
      let start: String
      let turns: Int?
      let winner: Corpus.Winner?
      let actions: [Corpus.Action]
    }
    let got = try JSONDecoder().decode(Played.self, from: Data(text.utf8))
    #expect(got.name == want.name)
    let agree = zip(got.actions, want.actions).prefix { $0 == $1 }.count
    if got.actions.count != want.actions.count || agree != want.actions.count {
      Issue.record(
        "\(want.name) leaves the corpus at action \(agree + 1): \(agree) of \(want.actions.count) agree")
    }
    #expect(got.turns == want.turns)
    #expect(got.winner == want.winner)
  }
}
