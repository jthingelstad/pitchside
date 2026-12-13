# Anonymous counts

Pitchside counts how often its tabs and the live scorer are shown and a few actions are
taken, and sends those counts to
[Tinylytics App analytics](https://tinylytics.app/docs/analytics/app-analytics) (the
owner, 2026-12-02, adopting app analytics for Throwing Wood and giving Pitchside a
collector of its own). This page is the one list of what is counted. A name not in these
tables cannot be sent: the kit takes only the members of two fixed lists (`CountedScreen`
and `CountedAction` in `PitchsideKit/Sources/PitchsideModel/AppCounts.swift`), never a
string.

## The rules

- **Scoring stays on the phone.** No game, event, throw, team or player name, event or
  place, score, note, photo or file name is sent. Only the counts below.
- **Counts only.** Each request is `{"platform", "app_version", "client_key", "events":
  [{"kind", "name", "count"}]}`, a name a screen or an action from the tables below.
- **Batched in memory.** Counts add up as (kind, name) pairs and go at most every three
  minutes (`AppCounter.flushEvery`), and when the app resigns or goes to the background:
  one POST of JSON with `Content-Type: application/json`, at most 100 events and 16 KB
  (the collector's limits are 100 and 32 KB). Fire and forget, off the main thread, a
  10-second timeout, an ephemeral session with no cookies or cache, the answer (202) never
  read. Counts that do not go are dropped: never kept on the device, never retried.
- **Platform** is always `iOS`: Pitchside is an iPhone app (an iPad or a Mac running it
  says `iOS` too).
- **`app_version`** is the marketing version (`CFBundleShortVersionString`, e.g. 1.0.1):
  never the build number, never the engine's version.
- **`client_key`** is a random UUID made once per UTC day and replaced at UTC midnight,
  held in memory only (a relaunch makes a new one, so the daily active count is an upper
  bound), never derived from or stored with anything about a person. Pitchside still has
  no UserDefaults.
- **Never in testing.** Nothing is sent from a Debug build, a simulator build, the kit's
  own Mac build (its tests), or a process with XCTest's environment or classes or a
  simulator's environment (`CountGate`, compiled and checked at run time;
  `AppCountsTests`). Release builds on devices send: TestFlight and the App Store. No
  test or tool sends to the collector.
- **The collector** is Pitchside's App analytics site,
  `https://tinylytics.app/collector/app/JjLmpnPefCWpGYduLSST` (a public site uid, not a
  secret; no key exists).

## The list

| Kind | Name | When |
| --- | --- | --- |
| screen | `/games` | The Games tab is shown. |
| screen | `/roster` | The Roster tab is shown. |
| screen | `/stats` | The Stats tab is shown. |
| screen | `/scorer` | The live scorer opens (a new game or one reopened). |
| action | `game_started` | Start scoring a new game. |
| action | `game_finished` | The game being scored ends. |
| action | `game_shared` | Share the .txt. |
| action | `file_imported` | A game file is opened and kept (Open file, or a file sent to Pitchside). |
| action | `pdf_exported` | Score sheet PDF is made. |

1.1.0 adds no count: signing in to Throwing Wood and its games section are not counted.
The account calls are their own requests to the Throwing Wood api
([DISTRIBUTION.md](DISTRIBUTION.md), "Data that leaves the device"), never mixed with the
counts.

## Changing the list

Add a member to `CountedScreen` or `CountedAction`, a row here, and its call site. Keep a
name short, lower case and fixed (`AppCountsTests.onlyTheListsNamesCanGo`). A new kind of
data, or anything that could tell one person from another, is a change to the App Privacy
answers in [DISTRIBUTION.md](DISTRIBUTION.md), the Games footer and the privacy page first.
