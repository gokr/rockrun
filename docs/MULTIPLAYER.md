# Rockrun Multiplayer

Local co-op for 1–4 players shipped in 1.1.0. This document records the
design as implemented plus the remaining race-mode plan.

## As implemented (co-op)

- **Shared world, shared screen**: one cave, one camera. The camera frames
  the alive heroes' centroid and zooms out (never in) up to `CameraMaxZoom`,
  clamped to the cave bounds.
- **Joining**: on the start screen (`phModeSelect`) each player slot joins
  with its movement keys or controller Start (`menu.handleLobby`). Enter / controller A starts the run with P1 always
  in. A slot can also join by cycling its miner.
- **Character picker**: each slot cycles Finn / Gus / Ruby / Ottoe
  independently of its input bindings (`gs.character`), via bumpers or
  Q/E, `,`/`.`, U/O, `[`/`]` (or numpad 7/9). `world.applyCharacter` swaps the
  AnimationSet on a live hero; animation names follow the chosen miner.
- **Per-player input**: distinct action names per slot (P4 also binds
  TGFH so laptops without a numpad can play)
  (`MoveLeftP2` … `MoveDownP4`, `MoveXAxisP2..4`, `MoveYAxisP2..4`) with
  `JOY_*_1..4` bindings. Pause/Restart/Credits/Quit stay global.
- **Lives and death**: per-player lives persist across the run
  (`gs.runLives`). A death costs a life, flashes the viewport, names the
  player and cause, and respawns at the nearest free spawn cell with an
  invulnerability window — the cave is never reloaded. With zero lives the
  hero is `down` (spectates); the run ends when every joined player is out.
- **Co-op rules**: shared diamond quota (`gs.collected`/`gs.needed`),
  shared score, exit opens at team quota and any player can finish the
  cave.
- **Players collide** with each other (`PlayerPart CheckMask 0xFFFF` since
  1.1.0; the earlier 0xFFFE experiment let heroes overlap).
- **HUD**: per-player lives lines plus the shared score, gem quota, timer
  and cave name.

## Data model

- `Player` (world.nim): `obj`, `index`, `inputSet`, `character`, spawn
  cell, `lives`, `down`, `respawnTimer`, `invulnTimer`, `currentAnim`,
  `digAnimTimer`.
- `gs` (game.nim): `joined: array[4, bool]`, `character: array[4, int]`,
  `playerCount`, `runLives`, `runDown`, shared `collected`/`needed`/`score`.
- `contacts.nim` attributes dig/collect/crush/exit to the touching hero
  through `world.playerOf`.
- Level symbols `@` = P1 and `2`/`3`/`4` = additional spawns; the level
  validator requires 1–4 spawns and exactly one exit.

## Startup test

`nimble test_mp` runs `--startup-test-mp`: two joined heroes, P2 spawn
and respawn, per-player collect attribution, shared quota and a coop
finish. The single-player test stays the primary regression suite.

## Future: race mode ("Diamond Rush")

- Per-player quota (e.g. `RaceQuotaPercent` of the level quota) so four
  players do not strip a cave bare; `tools/genlevels.py` must guarantee
  enough diamonds for four players and roughly equidistant spawns.
- Exit visually opens when the first player reaches their quota; touching
  it only completes the cave for a player who met theirs (others get the
  "Need N more diamonds" message).
- First quota-holder through the exit wins: standings screen, per-player
  score/time bonus, next cave loads.
- `phModeSelect` gets a mode choice; new phase for race standings.
- Split-screen is a documented stretch goal; networking is out of scope
  (the physics step is variable-dt, so lockstep determinism is not
  available without engine changes; a host-authoritative event/state
  protocol would be the route).
