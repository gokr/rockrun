# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.4.0] - 2027-01-01

Networked multiplayer, a headless dedicated party server, collectible bombs -
and a physics fix for the big caves.

### Added

- **Heroes face where they run.** The miner sprite is mirrored on a
  horizontal change of direction (`Player.facing`, `setFlip`), so a hero
  turns left/right instead of sliding sideways. The facing is replicated
  in the snapshot (`NetHeroFlagLeft`); the predicted local hero sets its
  own from the live input.
- **A 4-frame run cycle.** The run strip (and its 3 colour variants) now
  has four distinct poses: the legs swing left/pass/right/pass while the
  arms run a quarter cycle behind, so no two frames are the same.
- **Collectible bombs.** Level symbol `B` places a bomb pickup (2 in
  cave 1). Walking into one puts it in your pocket (the HUD shows `B1`
  next to your lives). Press the plant key (1/2/3/4, or controller B) to
  drop it in your cell: a 2.5 s fuse burns down with a pulsing sprite and
  then it explodes - a 5x5 blast that clears the terrain, shatters
  boulders and kills heroes and creatures in it, with a fireball,
  dust storm and screen shake. Bomb counts per player, planted bombs (with
  their fuse state) replicate over the network; the fuse runs on the host.
- **Amoeba growth is animated.** A newly grown slime cell spawns a
  one-shot "grow" overlay (`AmoebaGrowFX`, a 4-frame blob that swells from
  a droplet to a full cell) on top of the slime, so the colony spreads
  visibly instead of squares popping in. The slime itself keeps its
  looping pulse.
- **Co-op boulder** (`BoulderCoop`, level symbol `C`): the size of the
  huge one but 8x the density. One hero cannot move it (the push is
  blocked and the rock stays exactly put); two heroes pushing it the same
  way shove it along at 120 units/s. It appears in cave 1's carved lane
  (row 18) and is covered by the multiplayer startup test (alone: 0
  units, together: 20+).
- `--no-sound`: mutes every sound effect and the music (all SFX go through
  `world.playSound`, so one switch covers the game).
- **Headless dedicated party server**: `build/server/rockrun --server
  [PORT]` runs one party with no window, no GL and no audio (ORX Dummy
  display/sound plugins). No local player - the first joiner takes slot
  0. A 4-character party token (readable alphabet, no 0/O/1/I/L) is
  printed at start and shared by the first joiner; joiners pass
  `--token XXXX` and a wrong one is refused. The server resets to a fresh
  cave and a new token when the last player leaves. ~15.9 MB RSS.
  Build with `nimble build_server`, test with `nimble test_server`.
- **Firefly explosions are now real explosions.** A firefly blast is a 5x5
  (radius 2) detonation instead of a 3x3 puff: a fireball plus a heavy dust
  storm, screen shake, and everything caught in it dies - heroes, other
  creatures (consumed, not chained: the original has no chain explosions)
  and boulders, which shatter.
- **A butterfly blast on amoeba crystallises it.** A butterfly exploding
  next to the slime turns the amoeba cells it catches into diamonds (the
  original's rule: a butterfly's explosion fills its 3x3 with diamonds
  wherever it is not steel or occupied).
- `--help` / `-h`: prints all options (display, network, game, testing)
  and controls, then exits before ORX opens a window.
- **Networked multiplayer** (host-authoritative listen server): run
  `rockrun --host [PORT]` on one machine and `rockrun --connect
  HOST[:PORT]` on the others (up to four players). The host owns the
  simulation (physics, dig/collect, creatures, amoeba, timer); clients
  send one input line per tick and render the host's snapshots. Built on
  ENet via the `enetnim` library: reliable channel for control (welcome,
  terrain grid, events) and an unreliable channel for the per-tick input
  and state streams. Joining mid-run works (terrain grid resend).
- `nimble test_net` / `tools/test_net.sh`: a loopback smoke test that
  starts a host and a client, checks the handshake, that the joining hero
  appears, and that the client's input actually moves its hero.
- The startup test (`--startup-test`) now also round-trips every wire
  message type and completes a real two-host ENet handshake.

### Fixed

- **Cave 5 (and 9) ran in slow motion - a physics spiral of death.** ORX
  steps the world `floor(dt * StepFrequency)` times per frame with no
  upper bound, so a cave that drops below 60 fps runs several physics
  steps per frame: cave 5 (385 bodies) fell to 8 fps, which meant a 125 ms
  frame, which ran 7 substeps, which made the next frame slower still
  (cave 9: 5 fps). Physics now runs at 30 Hz (`StepFrequency = 30`) with
  `Interpolate = true` so rendering stays smooth between steps: cave 5
  went 8 -> 49 fps and cave 9 5 -> 52 fps. The debug build was also
  checked and is NOT the cause (debug and release measure the same; the
  time is inside Box2D). `ROCKRUN_FPS=1` prints a frame-rate line every
  2 s.
- **The amoeba growth sweep was never actually played.** ORX only *creates*
  the animations reachable from an animation set's `StartAnimList`; `Grow`
  was not in it, so `setCurrentAnim("Grow")` returned FAILURE and every
  new slime cell simply popped in. The list is now `Pulse # Grow` (first
  entry is still the initial animation) and the startup test asserts that
  `Amoeba` can switch to `Grow` - it fails if the entry is dropped.
- **The growth sweep came in from the wrong side vertically.** ORX rotates
  clockwise with +y down, so the rotation that makes the strip sweep in
  from the parent cell is atan2(dy, dx) in screen axes - the vertical
  cases were negated. Growth directions now come from one helper
  (`world.growAngle`).
- **The client never animated amoeba growth.** The terrain diff carries no
  parent cell, so a client now infers it from a neighbouring amoeba cell
  and plays the same sweep (the full grid sent at join does not animate).
- **The co-op boulder no longer has custom push logic.** The hand-written
  reach/touch heave rule (and `driveCoopBoulders`, `coopPushBlocked`,
  `CoopTouchReach`) is gone: the boulder is just very heavy physics
  (density 96, mass ~11 vs a hero's 0.11), so pushing it alone barely
  moves it and several heroes pushing together add up through the physics
  solver. It is a shade bigger than the huge boulder and tinted
  iron-blue so "needs two people" reads at a glance.
- **Heroes now visibly face the direction they walk.** The sprite was a
  fully front-facing symmetric figure, so the horizontal flip changed
  nothing on screen. The miner art is now a 3/4 view facing right
  (backpack on the left, lamp and nose on the right, eyes right of
  centre), so the mirror reads as "turned left". The facing flip is
  asserted in the startup test (walk left -> mirrored, right -> not).
- **The amoeba grows INTO a cell instead of popping in.** The growth
  overlay is drawn as a blob sweeping in from the parent side (rotated to
  the direction the slime actually grew), with a bright leading rim, and
  the test asserts the overlay exists and carries the flow-in rotation.
- **Co-op boulder blocked the hero from any distance.** The "one hero
  cannot push it" rule used the same 140-unit reach as "who is heaving
  with me", so a hero pointing at the rock from four cells away had its
  speed zeroed - an invisible wall. The block now applies only at
  touching distance (`CoopTouchReach` = 56 units); approaching the rock
  is free, leaning on it alone is not.
- **The amoeba growth animation was invisible.** The grow overlay was a
  64px strip at Scale 0.125 = 8x8 px. It is now a 256px strip (one cell,
  like the slime) built from the slime texture itself, and it swells from
  a bright bud to a full cell.
- **Amoeba pulse was too subtle to see.** The looping pulse varied
  brightness by only +-8%; it now swings 0.72 -> 1.22 with the bubbles
  scaling along, so the colony visibly breathes.
- **The co-op boulder looked like the huge one.** It is now a shade
  bigger (58.88 vs 53.76 units) and tinted iron-blue, so "needs two
  people" reads at a glance.
- **Prediction polish.** The client's predicted hero now steps with the
  host's fixed 60 Hz timestep (a frame-rate dependent step drifted and
  got corrected every snapshot), does not walk into brick/steel/amoeba
  cells, only predicts while the cave is actually being played (it used
  to nudge the hero during the intro/countdown/pause), and plays its own
  run/idle animation instead of waiting a round trip for the host's.
- **Amoeba colonies turning into boulders desynced and hung network
  clients.** The snapshot entity counts (heroes/boulders/gems/creatures)
  were `uint8`; an amoeba colony that grows to its 200-cell limit turns
  into boulders, which on a big cave pushed the world past 255 rocks. The
  count then wrapped: the client read a truncated boulder list and parsed
  the remainder of the message as garbage gems/creatures - the colony
  appeared to become empty space, and the client churned object creation
  and destruction every tick until it stalled. The counts are `uint16`
  now, `decodeState` requires the reader to land exactly on the end of the
  message (so a desynchronised field is rejected rather than decoded into
  nonsense), and the boulder entry lost the fields a client never used
  (`vx`, `vy`, `spin` - it has no simulation) with the rotation quantised
  to a 16-bit turn, keeping a 520-boulder snapshot at 5.7 KB.
  `NetProtocolVersion` is 2.
- **Removed the `--sand` option.** The experimental loose-sand mechanic
  (boulders pressing refined grains dynamic) never earned its keep: it was
  off by default, heavy on large caves, and not replicated over the
  network. Refined sand is simply static again, and a boulder resting on a
  grain still eats it.
- **Client-side Pause/Restart desynced the cave.** On a client those keys
  acted locally: `setEnginePaused(false)` re-enabled the physics simulation
  the client disables on purpose, and `reloadLevel()` reloaded the cave
  from the local level definition - undoing every dug cell, because the
  host's terrain shadow was unchanged and it never diffed them again. They
  now show "Only the host can pause / restart the cave".
- **Quitting left a ghost hero.** The session was never torn down on exit,
  so `Bye` was never sent and the host waited for the ENet timeout. A
  client's `Bye` now drops its slot immediately (and no longer stops the
  whole session, which was a bug in the first cut of this fix), and a
  host's `Bye` tells the clients the game is over.
- **Heroes were effectively invincible: the crush rule read stale speeds.**
  Boulder/hero contacts are queued during the physics step and drained a
  frame later, by which time Box2D's solver has already zeroed the landing
  boulder's velocity. `boulderApproach` read the live speed, so a real
  landing looked like a gentle settle (`closing` ~ 0) and the crush never
  fired. It now uses the existing pre-step speed snapshot (the same one
  landing sounds use), and hero speeds are snapshotted too. This was
  latent before netplay; networking changed the frame phasing enough to
  expose it.
- **One fine grain vanished per refined sand cell on network clients.**
  The `TerrainGrainBit` marker was 0x100, which collides with grain slot 8
  (`1 shl 8`), so an intact cell encoded as 0xFFFF and the client decoded
  it as 15 grains. The collision also made the value identical on both
  sides, so the terrain diff never corrected it. Terrain cells are 32-bit
  now with the marker at bit 16.
- **Boulders did not rotate on network clients.** The snapshot carried
  position and velocity only; it now also carries the world rotation and
  angular velocity, which the client applies with `setWorldRotation` /
  `setAngularVelocity`.
- **The full terrain grid overflowed the message cap for big caves.**
  With 4-byte cell codes Level 9 (88x50) needs ~17.6 KB against the 8 KB
  snapshot limit, so a client joining a large cave got no grid at all.
  The grid now has its own 64 KB limit (`NetMaxTerrainMessageSize`) and
  ENet fragments it reliably.
- **Fine sand was removed in the wrong order on network clients.** The
  terrain grid carried only a grain *count* per cell, so the client
  deleted an arbitrary subset (its last entries, i.e. bottom-up) instead
  of the grains the host actually dug - visible in play as a big dirt
  block smearing upwards/away while the host's grain vanished in place.
  Terrain cells are now 16-bit: the kind in the low byte plus, for
  refined sand, the bitmask of the 16 sub-cell grains that remain, so
  both sides remove exactly the same grains.
- **Network clients saw no particle effects.** A client runs no physics
  contacts or creature code, so the host's dust puffs and gem sparkles
  never appeared there. `world.spawnBurst` now reports through an
  optional host-side sink, forwarded as a small unreliable `Fx` message
  and replayed locally on the client.
- **Dug terrain never reached network clients.** The cave grid was sent
  once at join and never again, so a client saw the cave as it was when
  it connected: dirt stayed put, blasts were invisible. The host now
  sends per-cell `TerrainDiff` messages every tick for the cells that
  changed (capped per tick), and a cave change broadcasts `LevelStart`
  plus a fresh full grid. A second joiner now also gets the grid (the
  "grid sent" flag was global, not per peer).
- **A network client never deleted anything.** The client frame
  early-returned before `world.flushDestroyed` / `flushPendingSpawns`,
  so removed objects (dug cells, collected gems, despawned snapshots)
  kept drawing.
- **Pause froze the game logic but not the physics.** ORX treats a
  `CLOCK_MODIFIER_MULTIPLY` of `0.0` as "modifier disabled", so boulders
  kept falling while the game said PAUSED. Pause now uses
  `orxPhysics_EnableSimulation(false)`, which freezes the simulation and
  still lets the update callback run (rendering, input, HUD).

### Changed

- `src/world.nim`: player slots are index-stable (`ensurePlayerSlot`,
  `hasPlayerSlot`, `spawnPlayerAt`, `appendPlayer`) so a network player
  can join slot 3 while the host plays slot 1, plus terrain grid
  snapshot/apply helpers and boulder size mapping. `config.nims` finds
  the `enetnim` checkout via `ENETNIM_DIR` (default `~/git/enetnim`).



## [1.3.0] - 2026-12-29

Five new caves, the homepage is live, and a batch of control and art fixes.

### Added

- Five new caves, taking the run from five to ten (`LevelCount = 10`):
  "The Shafts" (a 40x58 vertical mine crossed by four open shafts),
  "Butterfly Garden" (wide gardens full of butterflies and brick),
  "Slime Works" (five competing amoeba colonies), "The Grand Cavern"
  (88x50, the biggest cave in the game) and "The Crucible" (four chambers
  around a steel-ringed stack, with huge guards at the exit). All are
  generated deterministically by `tools/genlevels.py` and start with room
  for four players.
- Startup validation now flood-fills each cave from the first spawn: a gem,
  the exit or a creature walled off behind steel or brick fails the config
  check instead of shipping an unwinnable cave.
- Homepage https://www.rockrun.win is live: a Nim + MummyX server in
  `website/server/rockrunwebsite.nim` serves the static site and reserves
  `/api/*` for future server-side features. Deployed as the container
  `rockrun-website` on wowbagger behind Caddy (port 18094). See AGENTS.md.
- Laptop-friendly P4 controls: player 4 can move with TGFH (in addition
  to the numpad) and cycle its miner with `[` / `]` (in addition to
  numpad 7/9), so a player without a numpad can play and pick Ottoe.

### Fixed

- The dig swing animation never reached the screen: ORX's `.` (immediate
  cut) prefix on the `Dig->` link made `setCurrentAnim("Dig")` fall
  straight back to Idle in the same frame, so the pickaxe was never
  visible. Removed the prefix for all four miners, and the startup check
  now only passes when ORX is actually showing Dig.
- Pickaxe art was clipped off the 96px frame and its handle covered the
  miner's face; the three swing frames are redrawn inside the frame so
  the pickaxe is readable at in-game size.

### Changed

- Cave music wraps around the five tracks for caves 6-10 (`modulo` instead
  of `clamp` in `music.trackForPhase`); clamping would have played the
  last track for every late cave.
- Fullscreen toggle moved to `F11` and screenshots to `F12` (F and H are
  now P4 movement keys); start-screen hints updated.
- More recognisable miners: Gus gets a bushy chin beard with a moustache,
  Ruby has long ginger hair with a side ponytail, eyelashes, rosy cheeks
  and lips, and Ottoe's robot face is silver with a glowing cyan eye pair,
  grille mouth and cheek rivets instead of a black face.

## [1.2.0] - 2026-12-28

Resolution independence, start screen with character picker, credits and
per-cave music, more cave elements, and a batch of creature, boulder and
sound fixes.

### Added

- **Start screen** using the supplied crew and logo artwork: logo, one
  card per controller slot with the four miner portraits (Finn, Gus,
  Ruby, Ottoe), join/ready state, a pulsing start prompt and control
  hints. Hidden once a run begins; gameplay HUD widgets hide behind it.
- **Per-controller character picker** on the start screen: every player
  slot cycles between the four miners independently of its input bindings
  (bumpers on the pad; Q/E, `,`/`.`, U/O, numpad 7/9 on the keyboard).
  Animation sets follow the chosen miner, so controller 2 can play Finn
  without breaking its inputs or animation names.
- **Credits screen** (`C` / controller `X`) listing every Kevin MacLeod
  track by its title and author plus the CC-BY 4.0 license line, per the
  incompetech FAQ, alongside art, font and code credits.
- **More music**: one looping Kevin MacLeod track per cave plus a
  dedicated start-screen theme, switched automatically by phase/cave
  (`src/music.nim`).
- **Resolution independence** from 720p to native 4K: the logical layout
  stays 1280x720 world units while viewports fill the real window/screen,
  so physics, speeds and collisions never change. The window is
  resizable, `F` toggles between the saved window and the monitor's
  native desktop fullscreen mode, and `--resolution WxH` / `--fullscreen`
  select it at startup.
- **High-density artwork** regenerated at 4x (256px tiles, 1024x256
  creature and amoeba strips, 96x96 miner frames for all four heroes) with
  object scales and physics boxes compensated so visible world sizes stay
  identical. Startup checks assert the viewport/camera layout and every
  object's world footprint.
- **Amoeba pulsating slime strip**: seamless full-bleed 4-frame looping
  texture (periodic fields wrapping in both axes) drawn through
  `AmoebaAnimSet` at the same 32-unit cell, so adjoining cells merge into
  one homogeneous mass.
- **Steel walls** (`W`, solid and immune to blasts) and **brick walls**
  (`#`, wreckable by creature blasts); cave borders are steel.
- **Amoeba** (`a`): classic growing slime that spreads into empty space
  and dirt, turns into diamonds when enclosed and into boulders past 200
  cells.
- **Creature explosions**: classic 3x3 blast; a butterfly bursts into a
  diamond per cell, a firefly leaves empty space.
- **Firefly/butterfly flight animation**: 4-frame wing-flap strips
  (`FireflyAnimSet`/`ButterflyAnimSet`).
- **Synthesized creature sounds**: firefly blast (`ExplodeSound`) and
  glassy butterfly shatter (`GlassSound`), generated by
  `tools/genassets.py`.
- **Rocky boulder impact samples** (CC0, deterministic, from
  `tools/genassets.py`): three medium-thud variations (`rock_land*.wav`)
  cycled for pebbles/classic boulders, a deeper boom (`rock_heavy.wav`)
  for big/huge boulders, and a crystal clink for gems. Replaces the thin
  Kenney land click.
- **Cross-platform distribution** (adapted from Tankfeud): Linux AppImage
  (`makelinux.sh`), Windows zip via a Vagrant VM (`makewindows.sh` +
  `scripts/*.bat`), macOS app bundle + DMG (`makemac.sh`), itch.io
  publishing (`publish.sh` via `butler`). Platform-aware `config.nims`.
- **App icon** generated into `assets/rockrun.png`.
- **Crew and logo artwork** under `assets/crew` and `assets/logos`, with
  a preview gallery (`assets/index.html`) and a standalone website
  (`website/`).

### Changed

- **Crush rules match classic Boulder Dash**: a boulder only crushes when
  it comes down onto the hero from above; shoving or rolling it into you
  from the side merely pushes. Fast landings are judged by momentum
  (mass x closing speed), slow settlements by weight (`HoldMass = 2.2`:
  every boulder except `BoulderHuge` can be held on the head).
- **Creator steering** follows the original BD rule: go straight while
  the cell ahead is free, turn only when blocked, plus corner checks so
  creatures cross open rooms and follow terrain instead of looping in
  four-cell orbits. Creatures collide with each other and never target
  the same cell; spawning inside solid terrain is rejected;
  creatures are dazed for a beat when the sand hiding them is dug away;
  reloading a cave destroys old creature bodies.
- **Creature crushing** is far more sensitive: any boulder that actually
  moves into a creature pops it, from any direction.
- **Boulder density 5 -> 12**: the normal boulder outweighs the player
  (~1.9x); pebbles stay pushable, medium rocks cannot be lifted and
  big/huge ones are effectively immovable.
- **Boulder holding actually works** (previously `HoldMass` was 0.3, so
  every rock beyond a pebble crushed on a gentle landing).
- **HUD**: gems and time stay visible during play; pause restores score,
  cave name and player lives; HUD renders through the dedicated
  `HudViewport` camera-space layer.
- **Death sequence**: red viewport flash, cause message naming the
  fallen player, blinking corpse; respawn picks the nearest free cell.
- **Round-start countdown**: 3-2-1 beeps and a long GO beep.
- **Digging no longer awards score** (diamonds and time bonus only).
- **Hero animation names are per miner** (`Idle`/`Run`/`Dig`, and
  `IdleP2..4` for Gus/Ruby/Ottoe), fixing shared-name frame collisions.
- **Crew names unified** as Finn, Gus, Ruby and Ottoe across the game,
  site and asset gallery.
- **Cave generation** scatters steel blocks, brick runs and amoeba blobs
  into all five caves and validates steel borders, blast-resistant
  layout, creature placement and amoeba growth room.

### Fixed

- **Huge boulder side-touch kill**: the weight crush rule fired for any
  closing approach regardless of direction, so nudging the huge boulder
  killed the hero who touched it. Only a boulder landing from above can
  crush now; startup config check asserts both sides.
- **Silent boulder landings**: impact speeds were measured a frame after
  the Box2D step (the solver had already zeroed falling bodies), the
  threshold (330 units/s) was above a one-cell drop's ~255 units/s, and
  the opening cave's boulder lands during the intro phase where contacts
  are ignored. Speeds are snapshotted before the step, the threshold is
  190, rock-on-rock uses the pair's closing speed with its own throttle,
  and the startup test drops a rock during play to assert the thud.
- Huge and big boulder impacts now play a heavier sample than pebbles.
- Wall objects leaked across level reloads; teardown validates ORX
  structure pointers and defers destruction to end of frame.
- Hero animation frame/section name collisions produced wrong frames.
- Respawn no longer places the player on a teammate's cell.
- Fine-sand bookkeeping reworked into a flat grain list with per-cell
  counts; destruction guards against same-frame double frees.
- Creature steering never stalls (stuck detection, blocked-target
  re-steering, 11px body) and startup test asserts cave-2 travel.
- Boulders scale jitter removed so adjacent rocks touch.
- Dig dust bursts halved; the dig swing animation plays every other dig
  with a visible pickaxe.
- Startup sound checks validate config/files instead of creating and
  deleting sounds in the same tick (which races miniaudio's loader).

## [1.1.0] - 2026-08-16

Local co-op multiplayer.

### Added

- Local co-op for 1-4 players: lobby join (movement keys or controller
  Start), per-player lives with respawn + invulnerability, shared diamond
  quota, group camera with zoom-out, `--startup-test-mp` scenario.
- Multiplayer plan document (`docs/MULTIPLAYER.md`), race mode future.

### Changed

- The single hero is now a `Player` record in `world.players` (physics
  object, spawn point, input set, animation state per player).
- Multi-spawn levels (`@`/`2`/`3`/`4`) and per-player input bindings
  (`MoveLeftP2..4` etc. for arrows/IJKL/numpad and controllers 2-4).
- Object destruction is deferred to end of frame (`flushDestroyed`) so
  newly created objects can never alias same-frame destroyed addresses;
  `destroyObject` validates ORX structure pointers (GUID check) and
  scrubs stale entries instead of crashing, the teardown pass is
  deduplicated, and fine sand grains are explicitly destroyed on reload.
- Heroes collide with each other again (`PlayerPart CheckMask 0xFFFF`);
  `Confirm` bound to `KEY_ENTER` (the ORX key name, `KEY_RETURN` was dead).
- HUD renders through a dedicated camera-space viewport (`HudViewport`)
  so text always draws on top; per-player lives lines replace the single
  LIVES counter.
- Creatures pressed against sand are dazed: when the blocking sand is
  dug away they take a beat to wake up (no movement, no kills), so
  digging into a hidden firefly gives a reaction window instead of
  instant death.
- Camera never zooms past the cave bounds.

### Fixed

- FX color takeover on hero respawn (`COMPONENT` colorspace).
- Lobby start on `KEY_ENTER`; P2 contact rules and heavier gravity.

## [1.0.0] - 2026-08-16

First stable release.

### Added

- Two new caves (Rumbling Depths 56x30, The Final Chamber 56x30) plus
  densified boulder fields in Rolling Fields and Deep Vault; First
  Descent stays a simple tutorial. Five caves in total.
- New huge boulder size ('R', ~54px) that crushes harder and can jam
  tunnels; generator and parser support it.
- Loose sand: refined grains are static by default, and a resting boulder
  slowly beds into loose sand, eating the grain it rests on (dust +
  creak) - simulated, always on.
- `--sand` opt-in: boulder-pressed grains turn dynamic and give way in a
  wedge below plus the column above the contact, capped at 300 loose
  grains so collapse cascades stay bounded.
- Fullscreen toggle (F key).

### Changed

- Creature steering hardened: smaller physics body (11px), blocked-target
  re-steering and a stuck timer; the startup test asserts cave-2
  creatures travel >200px so steering stalls fail CI.
- Fine-sand bookkeeping reworked into a flat grain list with per-cell
  counts (no stale pointers); destruction guards against same-frame
  double frees.
- Press Start 2P font replaced with Bungee (SIL OFL), rasterized at 64px
  for thick strokes; HUD renders through its own viewport so text always
  sits on top of the world.
- HUD text scales, positions and colors tuned for readability.
- 60Hz simulation clock (`MainClockFrequency = 60`) so heavy caves no
  longer run in slow motion below display refresh rate.

### Fixed

- Wall objects leaked across level reloads (the "second brick rectangle"
  in cave 2, which also physically blocked the hall).
- Boulders scale jitter removed so adjacent rocks touch.
- Typefaces load through the Font resource group - the custom font had
  never actually loaded before.
- Dig dust bursts halved and the dig swing animation plays every other
  dig with a visible pickaxe.
- Creature explosion no longer leaves dangling tracking records.

## [0.3.2] - 2026-08-16

HUD rendering fix, finer sand and tighter hero.

### Fixed

- HUD now lives in the main viewport via `ParentCamera` objects; the
  second HUD viewport is gone. It caused the world to render twice
  (offset copy of the cave border visible in scrolling caves).
- Hero animation pivot: `Pivot = center` on the animation set keeps the
  sprite aligned with the physics body.
- Dig envelope tightened (30x34px) so tunnels match the figure size
  instead of digging a much wider/higher path than the player.

### Changed

- Fine sand is now 4x4 (8px blocks) with a pebble-richer texture; coarse
  blocks use Repeat (4,4) to stay seamless.
- Dig animation loops while digging and includes a procedurally drawn
  pickaxe swing (wound-up, overhead, swung-down).
- Fireflies/butterflies enlarged (scale 0.34, ~22px).
- Cave 2 start area: wide carved corridor into the left shaft and
  two-row-tall entrances into the central hall.

## [0.3.1] - 2026-08-16

Animation wiring, tunnel routing and text size fixes.

### Fixed

- Player animation actually plays: ORX attaches animations through the
  `AnimationSet` object property and an `AnimationList` of animation
  sections, not an `AnimSet` property. Each animation (Idle/Run/Dig) is
  now its own 24px strip with a Dig->Idle link.
- Player visual size: 24px animation frames are rendered at object scale
  1.25 (~30px hero); the physics box was re-derived to stay 26px.
- Cave 2 now has a clearly visible tunnel from the start pocket through
  the left shaft into the central hall.

### Changed

- HUD text enlarged (~40px glyphs) with re-tuned positions and a shorter
  hint line that fits 1280px.

## [0.3.0] - 2026-08-16

Creatures, readable retro font and an animated hero.

### Added

- Fireflies and butterflies: classic wall huggers that move smoothly
  between cell centers with deterministic turn decisions (firefly keeps
  the wall left, butterfly right), kill the player on touch, and burst
  into nine diamonds when crushed by a fast-falling boulder.
- Procedural firefly/butterfly sprites in `tools/genassets.py`.
- Press Start 2P pixel font (SIL OFL) for the whole HUD; much more
  readable than the built-in font at the same size.
- Animated adventurer hero (Kenney Pixel Platformer, CC0): 13-frame
  strip with idle/run/dig cycles, switched by `movement.updatePlayer`.

### Changed

- Fine sand now splits into 3x3 blocks (10.7px) instead of 2x2 for a
  finer dig feel; seamless swap kept via `Repeat = (3, 3)` on the coarse
  block texture.
- Boulder scale jitter removed so adjacent rocks physically touch.
- Cave 2 redesign: tunnels into the central hall for clearer routing.
- Dig scanning is windowed around the player with cached static cell
  centers (per-frame ORX calls no longer scale with the whole cave).

### Fixed

- Creature steering uses a static occupancy map (walls + live sand)
  instead of physics queries.

## [0.2.0] - 2026-08-15

Bigger window, finer sand, three rock sizes and custom graphics.

### Added

- Two-tier sand subdivision: 32px sand blocks start coarse with a seamless
  2x2-tiled texture and silently split into four 16px blocks near the
  player. Cuts physics body count by ~4x versus a fully fine cave while
  digging stays granular.
- Boulders in three sizes (BoulderSmall/Boulder/BoulderBig, marked
  o/O/Q in level data) with auto-sized physics spheres matching visuals.
- Procedural textures via `tools/genassets.py` (CC0): rocky boulders in
  three seeds, faceted teal diamond, organic 16px-friendly sand.

### Changed

- Window now 1280x720 with proportionally larger HUD text and messages.
- Physics parts sized to match their graphics (boulder = auto sphere of
  object's size, player box 26px, gem solid 27px + 30px collection sensor).
- Player scale 0.5 with a 26px physics box; physics-design note retained:
  dynamic bodies stay slightly smaller than the 32px cell.

### Fixed

- Sand refinement could leave a stale sub-block pointer after contact
  destruction; now unlinked centrally in `destroySmallSand`.
- Contact-kind matching is prefix-based so Sand32/Sand16/BoulderSmall/
  BoulderBig classify correctly.

## [0.1.0] - 2026-08-15

First working release.

### Added

- Physics-first Boulderdash-like core on Norx/ORX: player, boulders, gems,
  dirt, walls and exit are all Box2D bodies. Digging removes solid dirt
  blocks, boulders roll and fall with sphere dynamics, gems tumble, and a
  fast downward-moving boulder crushes the player.
- Anti-gravity player controller with full analog support: left stick and
  d-pad on SDL gamepads, WASD/arrows on keyboard.
- Three validated caves (40×22 up to 48×26) produced by a deterministic
  level generator (`tools/genlevels.py`) with seeds, structural checks and
  guaranteed start/exit placement.
- Contact-event-driven game rules: dig-on-contact, gem collection through
  non-solid sensor parts, exit completion, crush detection, and rate-limited
  land/clink/push audio feedback.
- Smooth camera follow with bounds clamping and death shake.
- Lives system (3/run), per-cave timers, time bonus on completion,
  score persistence across caves, retry flow and game-over/game-clear states.
- Pause that freezes the physics simulation via a zero dt clock modifier.
- Background music (Kevin MacLeod's "8bit Dungeon Level", CC-BY 4.0),
  digging/land/clink/collect/push/win/lose sound effects (Kenney CC0).
- Grid-filling visuals: dirt/wall/boulder/gem/exit/player textures with
  subtle rotation, tint and scale jitter and loop-primed sparkle/glow FX.
- Dedicated screen-aligned HUD viewport (score, gems, time, lives, cave
  name), guaranteed drawn above the cave via creation order and Z separation.
- `H`/LThumb screenshots via orxScreenshot.
- Scripted in-engine startup test (`--startup-test`) covering config
  integrity (bindings incl. joystick, objects, sounds, music, levels),
  a boulder gravity drop, scripted digging/collection run, camera bounds,
  and a teleported exit-completion into the second cave, including PNG
  capture for visual review.
- Debug build linked against liborxd, release task linked against liborx.

[1.4.0]: https://github.com/gokr/rockrun/compare/v1.3.0...HEAD
[1.3.0]: https://github.com/gokr/rockrun/releases/tag/v1.3.0
[1.2.0]: https://github.com/gokr/rockrun/releases/tag/v1.2.0
[1.1.0]: https://github.com/gokr/rockrun/releases/tag/v1.1.0
[1.0.0]: https://github.com/gokr/rockrun/releases/tag/v1.0.0
