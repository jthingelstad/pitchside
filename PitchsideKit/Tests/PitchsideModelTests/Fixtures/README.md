`record-games.json`: kubb-engine v1.5.0's record-mode games (`tests/fixtures/record/games.lua`),
each with its setup, its events, and the file and warnings the engine's own `record.build`
gives for them (desktop Lua 5.4 on the tag, read only). The names are made up.
RecordTests replays each through `RecordScorer` and expects the same file byte for byte.
Remake it when the engine moves (scripts/record-fixtures.sh). Remade at v1.5.0 it is byte for
byte what v1.1.0 gave: record mode's files did not change between them.

`saved-1.0.0/`: a store as Pitchside 1.0.0 left it on engine v1.1.0 (`games/<uuid>/` with
`game.json`, `events.jsonl` and `game.txt`): every record fixture game finished, the worked
example with an undo, a redo and an undone correction in its journal, and the example
again part way, still on the pitch. Made once, by replaying the fixtures through 1.0.0's
`RecordScorer` (app version `1.0.0`). Never remake it: it stands for what scorers saved.
SafeReadingTests opens each on the current engine.
