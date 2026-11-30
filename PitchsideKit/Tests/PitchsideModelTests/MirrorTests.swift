import Foundation
import Testing

@testable import PitchsideModel

/// The copies of finished games in the folder Files shows (GameMirror), against
/// temporary folders: real iCloud is not reachable from a test.
@Suite struct MirrorTests {
  let dir = FileManager.default.temporaryDirectory.appending(path: "pitchside-mirror-\(UUID().uuidString)")
  var cloud: GameMirror.Place {
    GameMirror.Place(.iCloud, folder: dir.appending(path: "cloud/Documents"), account: "first")
  }
  var local: GameMirror.Place { GameMirror.Place(.local, folder: dir.appending(path: "local/Documents")) }
  var mirror: GameMirror {
    GameMirror(index: dir.appending(path: "support/mirror.json"), zone: TimeZone(identifier: "America/Chicago")!)
  }

  /// 2026-11-21 14:05 Central.
  static let start = Date(timeIntervalSince1970: 1_795_291_500)

  func entry(_ id: UUID = UUID(), teams: String = "Mossy Stakes v Crooked Crowns", text: String = "1. I -\n",
             at: Date = start) -> GameMirror.Entry {
    GameMirror.Entry(id: id, created: at, teams: teams, text: text)
  }

  func names(_ place: GameMirror.Place) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: place.folder.path)) ?? []).sorted()
  }

  func read(_ place: GameMirror.Place, _ name: String) -> String? {
    try? String(contentsOf: place.folder.appending(path: name), encoding: .utf8)
  }

  @Test func namesAreReadableAndSafe() throws {
    #expect(GameMirror.clean("Birch: the/Batons?") == "Birch the Batons")
    #expect(GameMirror.clean("..hidden") == "hidden")
    #expect(GameMirror.clean("  \n ") == "Team")
    #expect(GameMirror.clean("Kubbkøbing Ås") == "Kubbkøbing Ås")
    #expect(GameMirror.clean(String(repeating: "x", count: 60)).count == 40)
    let r = mirror.sync([entry()], to: local)
    #expect(r.problems.isEmpty)
    #expect(names(local) == ["2026-11-21 1405 Mossy Stakes v Crooked Crowns.txt"])
  }

  @Test func onlyFinishedGamesScoredHereAreMirrored() throws {
    let store = try scratch()
    var done = try sampleGame(store)
    done.status = .finished
    var playing = try sampleGame(store)
    playing.status = .playing
    let opened = Game(origin: .file("x.txt"), status: .finished)
    let entries = GameMirror.Entry.finished([done, playing, opened]) { _ in "text" }
    #expect(entries.map(\.id) == [done.id])
    #expect(entries.first?.teams == "Mossy Stakes v Crooked Crowns")
  }

  @Test func collisionsAreNumberedAndStayPut() throws {
    // Started the same minute: the one that sorts first (by id) keeps the plain name.
    let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
    let first = entry(ids[0], text: "first\n")
    let second = entry(ids[1], text: "second\n")
    mirror.sync([first, second], to: local)
    #expect(names(local) == [
      "2026-11-21 1405 Mossy Stakes v Crooked Crowns 2.txt", "2026-11-21 1405 Mossy Stakes v Crooked Crowns.txt",
    ])
    #expect(read(local, "2026-11-21 1405 Mossy Stakes v Crooked Crowns.txt") == "first\n")
    // Deleting the first does not move the second into its name.
    mirror.sync([second], to: local)
    #expect(names(local) == ["2026-11-21 1405 Mossy Stakes v Crooked Crowns 2.txt"])
  }

  @Test func filesTheAppDidNotWriteAreLeftAlone() throws {
    try FileManager.default.createDirectory(at: local.folder, withIntermediateDirectories: true)
    let theirs = local.folder.appending(path: "2026-11-21 1405 Mossy Stakes v Crooked Crowns.txt")
    try Data("someone else's\n".utf8).write(to: theirs)
    let game = entry()
    mirror.sync([game], to: local)
    #expect(read(local, "2026-11-21 1405 Mossy Stakes v Crooked Crowns.txt") == "someone else's\n")
    #expect(read(local, "2026-11-21 1405 Mossy Stakes v Crooked Crowns 2.txt") == game.text)
    mirror.sync([], to: local)
    #expect(names(local) == ["2026-11-21 1405 Mossy Stakes v Crooked Crowns.txt"])
  }

  @Test func aChangedFileIsRewrittenAndAnUnchangedOneIsNot() throws {
    let id = UUID()
    mirror.sync([entry(id, text: "one\n")], to: local)
    #expect(mirror.sync([entry(id, text: "one\n")], to: local).written.isEmpty)
    let r = mirror.sync([entry(id, text: "two\n")], to: local)
    #expect(r.written.count == 1)
    #expect(read(local, names(local)[0]) == "two\n")
  }

  @Test func aRenamedTeamRenamesTheCopy() throws {
    let id = UUID()
    mirror.sync([entry(id)], to: local)
    let r = mirror.sync([entry(id, teams: "Mossy Stakes v Pine Kings")], to: local)
    #expect(r.moved == ["2026-11-21 1405 Mossy Stakes v Pine Kings.txt"])
    #expect(names(local) == ["2026-11-21 1405 Mossy Stakes v Pine Kings.txt"])
  }

  @Test func deletedInPitchsideIsRemovedAndDeletedInFilesComesBack() throws {
    let keep = entry(teams: "A v B")
    let gone = entry(teams: "C v D")
    mirror.sync([keep, gone], to: local)
    #expect(names(local).count == 2)
    mirror.sync([keep], to: local)
    #expect(names(local) == ["2026-11-21 1405 A v B.txt"])
    // The scorer deletes it in Files: the game is still in Pitchside, so it returns.
    try FileManager.default.removeItem(at: local.folder.appending(path: "2026-11-21 1405 A v B.txt"))
    mirror.sync([keep], to: local)
    #expect(names(local) == ["2026-11-21 1405 A v B.txt"])
  }

  @Test func aDraftAppearsOnlyOnceFinishedAndLeavesWhenReopened() throws {
    let store = try scratch()
    var game = try sampleGame(store)
    game.status = .playing
    mirror.sync(GameMirror.Entry.finished([game]) { _ in "draft\n" }, to: local)
    #expect(names(local).isEmpty)
    game.status = .finished
    mirror.sync(GameMirror.Entry.finished([game]) { _ in "final\n" }, to: local)
    #expect(names(local).count == 1)
    game.status = .playing
    mirror.sync(GameMirror.Entry.finished([game]) { _ in "draft\n" }, to: local)
    #expect(names(local).isEmpty)
  }

  @Test func aFolderThatDisappearsIsMadeAgain() throws {
    mirror.sync([entry()], to: local)
    try FileManager.default.removeItem(at: local.folder)
    let r = mirror.sync([entry()], to: local)
    #expect(r.problems.isEmpty)
    #expect(names(local).count == 1)
  }

  @Test func aBrokenFolderReportsAndKeepsTheRecord() throws {
    // The folder's path is a file: nothing can be written there.
    try FileManager.default.createDirectory(at: dir.appending(path: "local"), withIntermediateDirectories: true)
    try Data().write(to: local.folder)
    let r = mirror.sync([entry()], to: local)
    #expect(!r.problems.isEmpty)
    #expect(mirror.loadIndex()["local"] == nil)
  }

  @Test func movingBetweenICloudAndThePhoneNeitherLosesNorDuplicates() throws {
    let a = entry(teams: "A v B")
    let b = entry(teams: "C v D", at: Self.start.addingTimeInterval(3600))
    // iCloud off: on the phone.
    mirror.sync([a, b], to: local)
    #expect(names(local).count == 2)
    // iCloud on: the copies move to iCloud and leave the phone's folder.
    mirror.sync([a, b], to: cloud, retiring: [local])
    #expect(names(cloud) == ["2026-11-21 1405 A v B.txt", "2026-11-21 1505 C v D.txt"])
    #expect(names(local).isEmpty)
    // iCloud off again (the container's files are no longer on this phone): back on it.
    try FileManager.default.removeItem(at: cloud.folder)
    mirror.sync([a, b], to: local)
    #expect(names(local).count == 2)
    // And on again, with the cloud's copies still there: no "2" duplicates.
    try FileManager.default.createDirectory(at: cloud.folder, withIntermediateDirectories: true)
    for n in ["2026-11-21 1405 A v B.txt", "2026-11-21 1505 C v D.txt"] {
      try Data((n.contains("A v B") ? a : b).text.utf8).write(to: cloud.folder.appending(path: n))
    }
    mirror.sync([a, b], to: cloud, retiring: [local])
    #expect(names(cloud) == ["2026-11-21 1405 A v B.txt", "2026-11-21 1505 C v D.txt"])
    #expect(names(local).isEmpty)
  }

  @Test func anotherICloudAccountsFilesAreNeverTakenAsOurs() throws {
    let id = UUID()
    mirror.sync([entry(id, text: "ours\n")], to: cloud)
    // Signed in to another account whose folder has a file of the same name.
    let other = GameMirror.Place(.iCloud, folder: dir.appending(path: "other/Documents"), account: "second")
    try FileManager.default.createDirectory(at: other.folder, withIntermediateDirectories: true)
    let name = "2026-11-21 1405 Mossy Stakes v Crooked Crowns.txt"
    try Data("theirs\n".utf8).write(to: other.folder.appending(path: name))
    mirror.sync([entry(id, text: "ours\n")], to: other)
    #expect(read(other, name) == "theirs\n")
    #expect(read(other, "2026-11-21 1405 Mossy Stakes v Crooked Crowns 2.txt") == "ours\n")
    // Deleting the game removes only the copy written in that account.
    mirror.sync([], to: other)
    #expect(names(other) == [name])
    // And the first account's record still knows its own copy.
    #expect(mirror.loadIndex()["icloud:first"]?[id]?.name == name)
  }

  @Test(arguments: ["unchanged", "correct", "rename", "delete", "retire"])
  func replacingAnIndexedFileInFilesKeepsTheReplacement(_ operation: String) throws {
    let game = entry()
    let name = try #require(mirror.sync([game], to: local).written.first)
    let original = local.folder.appending(path: name)
    let moved = local.folder.appending(path: "My saved score.txt")
    try FileManager.default.moveItem(at: original, to: moved)
    try Data("my document".utf8).write(to: original)
    let report: GameMirror.Report
    switch operation {
    case "unchanged": report = mirror.sync([game], to: local)
    case "correct": report = mirror.sync([entry(game.id, text: "corrected")], to: local)
    case "rename": report = mirror.sync([entry(game.id, teams: "Birches v Crowns")], to: local)
    case "delete": report = mirror.sync([], to: local)
    default: report = mirror.sync([game], to: cloud, retiring: [local])
    }
    #expect(report.problems.isEmpty)
    #expect(read(local, name) == "my document")
    #expect(read(local, moved.lastPathComponent) == game.text)
    if operation == "delete" || operation == "retire" {
      #expect(mirror.loadIndex()[local.scope]?[game.id] == nil)
    } else {
      let owned = try #require(mirror.loadIndex()[local.scope]?[game.id])
      #expect(owned.name != name)
      #expect(read(local, owned.name) == (operation == "correct" ? "corrected" : game.text))
    }
  }

  @Test func anUnindexedIdenticalFileDoesNotBecomeOurs() throws {
    let game = entry()
    let name = mirror.base(game) + ".txt"
    try FileManager.default.createDirectory(at: local.folder, withIntermediateDirectories: true)
    try Data(game.text.utf8).write(to: local.folder.appending(path: name))
    mirror.sync([game], to: local)
    #expect(names(local).count == 2)
    mirror.sync([], to: local)
    #expect(names(local) == [name])
  }

  @Test func anUnverifiedDestinationKeepsTheRetiringCopyForRetry() throws {
    let game = entry()
    let name = try #require(mirror.sync([game], to: cloud).written.first)
    mirror.sync([game], to: local)
    let target = cloud.folder.appending(path: name)
    let placeholder = cloud.folder.appending(path: ".\(name).icloud")
    try FileManager.default.moveItem(at: target, to: placeholder)
    let report = mirror.sync([game], to: cloud, retiring: [local])
    #expect(!report.problems.isEmpty)
    #expect(read(local, name) == game.text)
    #expect(mirror.loadIndex()[local.scope]?[game.id] != nil)
    try FileManager.default.moveItem(at: placeholder, to: target)
    mirror.sync([game], to: cloud, retiring: [local])
    #expect(names(local).isEmpty)
  }

  @Test func incompleteStoreScansKeepCopiesUntilAReopenOrDeletionIsConfirmed() throws {
    let store = try scratch()
    var game = try sampleGame(store)
    game.status = .finished
    try store.save(game)
    try store.writeFile("finished", for: game.id)
    let service = GameMirrorService(mirror: mirror, local: local.folder, cloud: { nil })
    func sync() { service.update(from: store.root); service.wait() }
    sync()
    let name = try #require(names(local).first)
    let games = store.root.appending(path: "games")
    let aside = store.root.appending(path: "aside")
    try FileManager.default.moveItem(at: games, to: aside)
    sync()
    #expect(read(local, name) == "finished")
    try FileManager.default.moveItem(at: aside, to: games)
    try Data("invalid".utf8).write(to: store.folder(game.id).appending(path: "game.json"))
    sync()
    #expect(read(local, name) == "finished")
    try store.save(game)
    try FileManager.default.removeItem(at: store.fileURL(game.id))
    sync()
    #expect(read(local, name) == "finished")
    let cloudService = GameMirrorService(mirror: mirror, local: local.folder, cloud: { cloud })
    cloudService.update(from: store.root)
    cloudService.wait()
    #expect(read(local, name) == "finished")
    #expect(names(cloud).isEmpty)
    game.status = .playing
    try store.save(game)
    sync()
    #expect(names(local).isEmpty)
    game.status = .finished
    try store.save(game)
    try store.writeFile("finished again", for: game.id)
    sync()
    #expect(read(local, name) == "finished again")
    try store.delete(game.id)
    sync()
    #expect(names(local).isEmpty)
  }

  @Test func aSlowOrFailingMirrorNeverHoldsUpTheJournal() throws {
    let store = try scratch()
    let game = try sampleGame(store)
    try store.save(game)
    let log = try store.log(game.id)
    let gate = DispatchSemaphore(value: 0)
    let service = GameMirrorService(
      mirror: mirror, local: dir.appending(path: "nowhere"),
      cloud: {
        gate.wait()  // iCloud taking its time
        return GameMirror.Place(.iCloud, folder: URL(fileURLWithPath: "/dev/null/Documents"))  // and failing
      })
    let before = Date()
    service.update([entry()])
    service.update([entry()])
    try log.append(kind: GameEvent.Kind.start, capture: Capture())
    try log.append(kind: "placeholder", capture: Capture())
    #expect(Date().timeIntervalSince(before) < 1)
    #expect(try store.log(game.id).events.count == 2)
    gate.signal()
    gate.signal()
    service.wait()
  }
}
