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
- Split-screen is a documented stretch goal.

## Networked multiplayer (host-authoritative, listen server)

Implemented. One machine hosts and plays; up to three more join:

```
rockrun --host [PORT]              # default port 7890; plays slot 1
rockrun --connect HOST[:PORT]      # joins as the next free slot
```

Design (see `src/net.nim`, `src/netproto.nim`):

- **Host-authoritative, no determinism needed.** The host owns the whole
  simulation - physics, digging, collecting, creatures, amoeba, timer and
  score. Clients never simulate the cave: they send one input line per
  tick and render the host's snapshots, so Box2D/LiquidFun never has to
  reproduce the same result on two machines. A client disables physics
  (`orxPhysics_EnableSimulation(false)`) so nothing fights the placement.
- **Wire protocol** (`src/netproto.nim`, pure Nim, no ORX/ENet): a tag
  byte plus little-endian fields. Positions are int16 fixed point at 1/8
  world unit. Messages: `Hello`, `Welcome` (assigned slot, cave index,
  quota/lives/score config), `LevelStart`, `Terrain` (the whole cell
  grid, 0 empty / 1 sand / 2 brick / 3 steel / 4 amoeba), `TerrainDiff`
  (only the cells that changed), `Event` (transient UI text), `Input`
  (seq + direction), `State` (the per-tick snapshot), `Bye`.
- **Two ENet channels.** Channel 0 is reliable for control (hello,
  welcome, terrain, events); channel 1 is unreliable for the per-tick
  input and snapshot streams, so a lost snapshot never blocks a level
  load. Messages are routed by message kind, not by channel - both
  directions share the unreliable channel (input up, snapshots down).
- **Entity counts are 16-bit and the decoder is strict.** They used to be
  `uint8`, which wrapped when an amoeba colony hit its 200-cell limit and
  turned into boulders on a big cave (Level 9 starts with 167): the client
  read a truncated boulder list and parsed the rest of the message as
  garbage gems - the colony looked like it became empty space and the
  client churned objects every tick. `decodeState` now also requires the
  reader to land exactly on the end of the message, so a desynchronised
  field is rejected instead of decoding into nonsense.
- **Snapshot.** The host packs the whole world every tick: heroes
  (slot, miner, animation, flags, lives, position, velocity, timers),
  boulders (stable id, size, position, rotation - as a 16-bit fraction of
  a turn; no velocity/spin, because a client has no simulation), gems,
  creatures, exit, plus score/quota/time/phase/flags. A full cave is a few hundred bytes
  (Level 1: 430 bytes), well below `NetMaxMessageSize`.
- **The full terrain grid has its own size limit** (`NetMaxTerrainMessageSize`
  = 64 KB): with 4-byte cell codes Level 9 (88x50) needs ~17.6 KB, far
  above the 8 KB snapshot cap. ENet fragments and reassembles the reliable
  packet, so the grid just needs the bigger allowance; the per-tick diff is
  capped separately at `NetMaxTerrainChanges` (~1.5 KB).
- **Entity identity.** The host hands out monotonic ids per object
  (`entityId`, tables pruned as objects die), because a destroyed body's
  pointer can be reused by the allocator and would otherwise alias a
  corpse on the client.
- **Terrain is replicated, not just sent at join.** The host keeps a
  shadow copy of the grid the clients were last told about and, at the
  end of every tick, sends a `TerrainDiff` with the changed cells (capped
  at `NetMaxTerrainChanges` per tick; the rest follows next tick).
  Digging, blast damage and amoeba growth all move cells, so this is what
  makes dirt disappear on a client. A peer that just joined gets the full
  grid (`Terrain`) instead of a diff it has no baseline for; a cave change
  broadcasts `LevelStart` and re-sends the full grid to everyone.
- **Terrain cells are 16-bit, not 8.** The low byte is the cell kind
  (0 empty, 1 sand block, 2 brick, 3 steel, 4 amoeba) and the high bit
  marks *refined* sand, whose low 16 bits are the **bitmask of the 16
  sub-cell grains** still present (`world.grainMask`). A count alone is
  not enough: the host digs specific grains, so the client has to remove
  the same ones. With only a count the client deleted an arbitrary subset
  (its last entries, i.e. bottom-up), which showed up in play as dirt
  sliding away upwards while the host's grain vanished in place.
  `setCellGrainMask` reconciles a cell by bit: it removes the grains the
  host removed and re-creates the ones it kept, at their exact sub-cell
  positions.
- **Particle bursts are replicated** (`nmFx`, unreliable, coalesced into
  one message per tick): `world.spawnBurst` calls an optional host-side
  `burstSink`, which `net.nim` installs while hosting and forwards as
  `(kind, position, count)`. A client runs no contacts/creatures code of
  its own, so without this it was FX-blind: the host showed dust puffs
  and gem sparkles, the client showed nothing. Bursts use their own
  message rather than a snapshot because they live for a couple of frames
  - a snapshot carries state, not one-shot events.
- **Joining mid-run** works: the client gets the cave's terrain grid,
  then the snapshot stream creates/moves/destroys its dynamic entities.
  After applying the grid the client drops the local level's own dynamic
  entities (`world.clearDynamicEntities`), so the host's set is the only
  one.
- **The client flushes the deferred delete/spawn queues** in its own
  frame path (it early-returns before the host's `flushDestroyed` /
  `flushPendingSpawns`); without that a dug cell or a collected gem keeps
  drawing forever.
- **Player slots are index-stable.** `world.ensurePlayerSlot` /
  `hasPlayerSlot` / `appendPlayer` keep `players[i]` equal to slot `i`
  (missing slots are inert placeholders), so a slot-3 join cannot shift
  the host's own hero.
- **Pause** uses `orxPhysics_EnableSimulation(false)`; the earlier
  zero-dt clock modifier was a no-op in ORX and let boulders keep
  falling. Contacts are also skipped while paused.

One subtlety the network mode exposed: contacts are drained a frame after
the physics step, so any decision that inspects velocities (the hero
crush rule, landing thud speeds) must use the pre-step speed snapshot
(`contacts.snapshotSpeeds`), not the live body speed - the solver has
already zeroed it by then, which made crushed heroes invincible.

## Dedicated (headless) party server

One party per process. Build with `nimble build_server` (which needs ORX
built with `-D__orxHEADLESS__`; see the notes below) and run:

```
build/server/rockrun --server [PORT] [--token XXXX]
```

- No window, no GL, no audio: the headless build links ORX's Dummy
  display and sound plugins.
- **No local player.** The cave loads with zero heroes and the clock is
  held until somebody joins; the first joiner gets **slot 0**.
- **Party token**: 4 characters from a 31-symbol alphabet (no 0/O/1/I/L,
  so it can be read out loud). Printed at startup, or fixed with
  `--token`. Clients join with `--token XXXX`; a wrong token is refused
  and the client shows "host closed the session". The first joiner is
  told the token in-game so they can pass it on out-of-band.
- When the last client leaves, the server reloads the cave, clears the
  heroes, generates a fresh token and waits again - ready for the next
  group.
- Footprint measured on this machine: **~15.9 MB RSS, 9 threads**, and a
  joining client adds ~5 KB. Several parties therefore want several
  processes (one per port) rather than one process serving many.
- Object configs carry an explicit `Size` because the physics shape used
  to come from the graphic size, and a headless build has no graphics -
  a zero-size Box2D box asserts in `b2PolygonShape::Set`.

`nimble test_server` (`tools/test_server.sh`) starts a server, checks the
token, refuses a wrong one, joins with the right one (slot 0, cave
visible) and verifies the reset for the next party.

Testing: `nimble test_net` (`tools/test_net.sh`) runs a host and a client
over loopback, checks the handshake, that the joining hero appears and
that the client's input moves its hero; `--startup-test` additionally
round-trips every message type and completes a real two-host ENet
handshake (`net.runNetSelfTest`). `ROCKRUN_NET_DIAG=1` prints snapshot
and event diagnostics.

Pause and restart belong to the host: a client pressing those keys gets
"Only the host can..." instead of acting on a cave it does not own.
Leaving sends `Bye`, so the host frees the slot at once (a host leaving
tells its clients the session is over); an out-of-lives hero stays in the
snapshot as a down hero with 0 lives so the client drops its sprite.

Client-side prediction (own hero only): the client applies its input
immediately with the host's fixed 60 Hz step, skips cells the hero cannot
enter (brick/steel/amoeba), only predicts while `phPlaying`, and drives its
own run/idle animation. Each snapshot echoes the last input the host
applied; the client drops acknowledged inputs, takes the host position as
truth at that sequence and replays what is still in flight (snap above 24
units, glide the rest in). Measured under a simulated 12-tick RTT: 0 hard
snaps, max error ~7 units.

Not done yet: prediction/rollback of the local hero (movement currently
round-trips through the host), interest management, a LAN discovery
lobby, in-game UI for hosting/joining (the flags are CLI-only), and
reconnection after a drop (a dropped client is simply marked down).
