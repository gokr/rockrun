# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

- Crush rules are now classic Boulder Dash: a boulder only crushes when
  it lands ON the hero from above. Shoving or rolling the huge boulder
  into the hero merely pushes - it used to kill whoever touched it, because
  the weight rule (`mass > HoldMass`) fired for every closing approach
  regardless of direction. Startup config check asserts both sides.
- Boulder sounds are actually audible now. Two bugs masked them: the
  impact threshold (330 units/s) was above the ~255 units/s of a one-cell
  drop so short falls never triggered, and the contact that fires when a
  boulder first lands in the cave happens while the cave is still in its
  intro phase (contacts are ignored then), so nothing was heard. The
  threshold is 190 (1.5 cells), a boulder landing on the cave floor during
  play is a regression check, and the thin Kenney land click was replaced
  with synthesized CC0 samples: a rocky thud for medium boulders, a deeper
  boom for big/huge ones, and a crystal clink for gems. Music volume is
  unchanged; impact volumes are raised.
- Start screen using the supplied crew and logo artwork: logo, four
  miner cards with portraits, join/ready state, a pulsing start prompt and
  controls hints. Hidden once a run begins.
- Per-controller character picker on the start screen: every player slot
  can cycle between Finn, Gus, Ruby and Ottoe independently of its input
  bindings (bumpers on the pad; Q/E, comma/period, U/O, numpad 7/9 on the
  keyboard). Animation sets swap by chosen miner, so controller 2 can play
  Finn without breaking its input or animation names.
- Credits screen (C / controller X) listing every Kevin MacLeod track by
  title plus the CC-BY 4.0 license line, font, art and code credits, as
  the incompetech FAQ requires for games.
- More music: one looping Kevin MacLeod track per cave plus a dedicated
  start-screen track, switched automatically when a cave loads.
- The amoeba now pulsates and reads as one homogeneous mass: its texture
  is a seamless, full-bleed 4-frame looping strip (no per-cell border)
  drawn as `AmoebaAnimSet` at the same 32-unit cell size.
- Boulder landing sounds fixed: impacts were measured a frame after the
  Box2D step, when the solver had already zeroed the falling body, so
  nothing ever exceeded the thud threshold. Speeds are now sampled before
  the step, and rock-on-rock landings use the pair's closing speed with a
  shorter throttle and a lower threshold (one-cell drops now thud).
- Resolution independence from 720p to native 4K on a TV: the logical
  layout is fixed at 1280x720 world units while viewports fill the real
  window/screen, so physics, speeds, collisions and gameplay are identical
  at any resolution. The window is resizable, `F` toggles between the
  saved window and the monitor's native desktop fullscreen mode (ORX's
  plain `SetFullScreen` reused the 720p window size), and
  `--resolution WxH` / `--fullscreen` select it at startup. Textures are
  regenerated at 4x density (256px tiles, 1024x256 creature strips, 96px
  miner frames for Finn, Gus, Ruby and Ottoe) with scales and physics
  boxes compensated so visible world sizes do not change; startup checks
  assert the viewport/camera layout and every object's world footprint.
- Crew names unified as Finn, Gus, Ruby and Ottoe across the site and
  asset gallery (previously Dynamo, Pit Bull, Rookie, Dirt Bot/Otto).
- Cross-platform distribution scripts (adapted from Tankfeud): Linux
  AppImage (`makelinux.sh`), Windows zip via a Vagrant VM
  (`makewindows.sh` + `scripts/*.bat`), macOS app bundle + DMG
  (`makemac.sh`), and itch.io publishing (`publish.sh` via butler).
  `config.nims` is now platform-aware (Windows cross build links the
  bundled orx.dll explicitly).
- App icon generated into `assets/rockrun.png` and bundled into the
  Linux AppImage template.
- Boulder holding actually works: `HoldMass` was 0.3 while the
  configured boulders weigh 0.50 (pebble), 0.97 (classic), 1.79 (big)
  and 2.72 (huge), so every rock beyond a pebble crushed the hero on a
  gentle landing. `HoldMass` is now 2.2 - every boulder except the
  largest can be held on the head, only `BoulderHuge` crushes. The
  startup config check asserts the four configured masses against the
  rule so the threshold can't silently drift again.
- Fireflies and butterflies flap while they fly: their sprites are now
  4-frame wing-flap strips (`tools/genassets.py`) played through ORX
  animation sets (`FireflyAnimSet`/`ButterflyAnimSet`), asserted by the
  startup config check.
- Creatures cross open rooms instead of spinning in four-cell loops,
  then follow terrain around corners. Reloading a cave removes old
  creature bodies, and creatures cannot spawn in solid terrain.
- During play the HUD shows gems and time. Pause brings back the
  controls, score, cave name and player lives.
- Creatures collide with each other and never target the same cell
  (previously `CreaturePart CheckMask 0xFF7F` let them pass through
  one another); steering also treats occupied cells as blocked.
- Crushing a creature now follows the original Boulder Dash split: a
  butterfly bursts into diamonds, a firefly explodes to empty space and
  leaves nothing behind. Previously both produced a 16-diamond burst.
- Creature crushing is far more sensitive: any boulder that actually
  moves into a creature pops it, from any direction (previously only a
  boulder falling onto a creature at close to full speed, via momentum,
  registered). A per-frame proximity test in
  `creatures.crushCreaturesByBoulders()` replaces the contact-only
  check, which never re-fired for a resting boulder.
- New synthesized creature sounds: a low blast when a firefly pops
  (`ExplodeSound`) and a glassy shatter when a butterfly bursts into
  diamonds (`GlassSound`), both generated by `tools/genassets.py`.
- New cave elements from the original Boulder Dash: **steel walls**
  (`W` in level data, riveted blue-grey plate) are solid and immune to
  explosions; **brick walls** (`#`) block everything too but a creature's
  3x3 blast wrecks them; **amoeba** (`a`, green slime) grows one cell per
  tick into empty space and dirt at the original's probabilities (slow
  for the first 40s, then the classically feared 25%/tick runaway), turns
  into diamonds when it is enclosed and into boulders once it exceeds 200
  cells. Cave borders are now steel so blasts can never breach the cave.
- Creature explosions now follow the original's 3x3 blast: every cell
  around the creature is wrecked (bricks, sand and amoeba all go, steel
  survives), leaving a diamond per cell for a butterfly and empty space
  for a firefly. Body replacements are queued for the next frame so
  nothing spawns inside a body that is only deleted at end of frame.
- Level generator (`tools/genlevels.py`) scatters steel blocks, brick
  runs and amoeba blobs into all five caves, and validates that cave
  borders are steel and every amoeba cell has room to grow.

## [1.1.0] - 2026-08-16

Local co-op multiplayer.

### Added

- Local co-op for 1-4 players: lobby join (movement keys or controller
  Start), per-player lives with respawn + invulnerability, shared diamond
  quota, group camera with zoom-out, `--startup-test-mp` scenario.

### Changed

- The single hero is now a `Player` record in `world.players` (physics
  object, spawn point, input set, animation state per player).
- Object destruction is deferred to end of frame (`flushDestroyed`) so
  newly created objects can never alias same-frame destroyed addresses;
  `destroyObject` validates ORX structure pointers and scrubs stale
  entries instead of crashing, the teardown pass is deduplicated, and
  fine sand grains are explicitly destroyed on level reload.
- Heroes collide with each other again; `Confirm` bound to KEY_ENTER (the
  ORX key name, KEY_RETURN was dead).
- HUD renders through a dedicated camera-space viewport (HudViewport) so
  text always draws on top; per-player lives lines replace the single
  LIVES counter; hero animation strips use one character consistently.
- Creatures pressed against sand are dazed: when the blocking sand is
  dug away they take a beat to wake up (no movement, no kills), so
  digging into a hidden firefly gives you a reaction window instead of
  an instant death - classic BD behavior.

### Changed

- Clearer death sequence: the viewport flashes red, a center message
  names the fallen player and cause ("P2 - CRUSHED BY A BOULDER") with
  their remaining lives, and the corpse blinks at ~10Hz until it
  respawns.
- Round-start countdown: after the cave intro, 3-2-1 beeps
  (synthesized WAVs) and a long final beep with GO! before play starts.
- Creature steering now matches the original Boulder Dash rule: go
  straight while the cell ahead is free, turn right (firefly, clockwise
  wall patrol) or left (butterfly) only when blocked. Previously the
  turn was preferred over straight, which made creatures zigzag across
  wide shafts and orbit in small squares in open halls instead of
  following the walls.
- Boulder crush is now momentum-based (mass x fall speed) instead of
  plain speed: a huge boulder crushes from a small drop, a pebble needs
  a long fall - size now matters for "brutal" rocks.
- Boulder holding: a boulder settling onto the hero slowly (dug out
  from underneath, closing below 250 px/s) is supported, and the crush
  decision is by weight - pebbles and classic boulders can be held on
  the head, big/huge crush even from a gentle landing. Fast arrivals
  are impacts judged by momentum as before.
- Boulder density 5 -> 12: the normal boulder outweighs the player
  (~1.9x), so pebbles stay pushable but medium rocks can't be lifted
  and big/huge ones are effectively immovable.
- Digging no longer awards score (diamonds and time bonus only).
- Respawn picks the nearest free cell: respawning on top of a teammate
  made the sprites overlap, which looked like the wrong player color.
- Players 2-4 now use their own colored sprite strips (green/blue/brown
  palette variants cut from the Kenney sheet) instead of a Color tint -
  each hero is visibly distinct without relying on ORX color
  multiplication.
- Countdown beats are all equal (0.5s); the first beat used to be 1.5s
  and the "3" text vanished mid-beat, leaving a blank pause.

## [1.0.0] - 2026-08-16

First stable release.

### Added

- Two new caves (Rumbling Depths 56x30, The Final Chamber 56x30) plus
  densified boulder fields in Rolling Fields and Deep Vault; First
  Descent stays a simple tutorial. Five caves in total.
- New huge boulder size ('R', ~54px) that crushes harder and can jam
  tunnels; generator and parser support it.
- Loose sand: refined 8px grains are static by default, and a resting
  boulder now slowly beds into loose sand, eating the grain it rests on
  (dust + creak) - simulated, always on.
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

[Unreleased]: https://github.com/gokr/rockrun/compare/v1.1.0...HEAD
[1.1.0]: https://github.com/gokr/rockrun/releases/tag/v1.1.0
[1.0.0]: https://github.com/gokr/rockrun/releases/tag/v1.0.0
