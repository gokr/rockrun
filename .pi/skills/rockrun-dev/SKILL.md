---
name: rockrun-dev
cluster: coding
description: "Rockrun development workflow: physics-driven Boulder Dash in Nim + Norx/ORX — build/test loop with the in-engine startup test, ORX config gotchas, level generation, and the local-multiplayer worktree workflow. Use whenever working in the rockrun repo (src/, data/config/, tools/genlevels.py)."
tags: ["nim", "orx", "rockrun", "game", "boulder-dash", "box2d", "norx"]
dependencies: []
composes: []
similar_to: ["coding-nim"]
called_by: []
authorization_required: false
scope: general
model_hint: claude-sonnet
embedding_hint: "rockrun nim orx norx box2d boulder dash levels.ini startup test multiplayer rockrun.ini"
---

# Rockrun Development

Physics-driven Boulder Dash successor: Nim 2.2+ on the Norx wrapper
(ORX 1.17 + Box2D/LiquidFun). Every boulder, gem, dirt block, wall and
hero is a Box2D body; game logic listens to contact events and nudges
heroes. Repo: `~/git/rockrun`; local co-op is on `main` (design and
race-mode plan in `docs/MULTIPLAYER.md`).

## Standard loop (after EVERY change to src/, data/config/, tools/)

0. **ORX/Norx behavior lookups**: use the global `orx_docs` tool (local
   source + wiki + doxygen) and the global `orx-dev` skill — never guess
   config semantics.

1. **Build**: `nim c -o:rockrun src/rockrun.nim` (debug → liborxd).
   `nimble release` for the release build (liborx).
2. **Test**: use the `rockrun_test` tool (build + run + verdicts + fresh
   screenshots in one call), or manually:
   `./rockrun -c test.ini --startup-test true`
   - **NEVER run the test without `-c test.ini`**: with VSync on,
     compositor throttling in automated environments can stall the
     renderer in `poll()` forever (observed on XWayland).
   - The test must print `Rockrun config checks passed`,
     `Rockrun engine checks passed`, `Rockrun completion checks passed`
     and exit 0. It plays the game (gravity drop, dig/collect run,
     creature explosion, exit completion into cave 2) and writes
     screenshots to `./screenshots/`.
3. **Review screenshots** after visual/engine changes.
4. **Regenerate levels** after changing `tools/genlevels.py`:
   `python3 tools/genlevels.py` (writes `data/config/levels.ini`).
5. Config edits: run `orx_ini_validate` — ORX fails silently on missing
   sections; the linter cross-checks Body/PartList/Graphic/AnimationSet/
   FX/Font/Camera references, sound/texture files, input bindings and
   level tables without launching the game.

## ORX config facts (hard-won)

- `#` is the LIST separator; `"..."` starts a BLOCK literal. Per-row
  level data uses one key per row (`Row0 = "..."`).
- Text objects need `Graphic = @` AND `Text = @` plus `Font = GameFont`;
  fonts live in data/font (added to the Texture storage group).
- The ini must be named after the executable: keep `rockrun.ini` in
  sync with `bin = "rockrun"` (config.nims / nimble), or tests built
  with a different `-o:` name fail to find config.
- Pure coordinates: 1 pixel = 1 world unit; physics
  `DimensionRatio 0.01`. Cell = 32 units.
- Static cells (dirt/wall) have full 32px bodies forming a lattice;
  dynamic entities are SMALLER than the cell (hero box 26px, boulder
  r=16, gem 22px) — full-size dynamic bodies wedge into the lattice.
- Sand is two-tier: 32px blocks silently refine into sixteen 8px grains
  (`SubGrid = 4`/`SubBlock` in world.nim) near heroes.
- The hero has `CustomGravity = (0, 0, 0)` (classic BD anti-gravity).
  Digging is proximity-based (`world.digAround`); floors need a
  downward input.
- ORX animations: OBJECT key is `AnimationSet`; the set lists
  `StartAnimList = Idle # Run # Dig`, each entry mapping `Name = Section`
  where the section carries Texture/KeyDuration; transitions are
  `Dig-> = .Idle`. Non-Finn miners use per-character animation names
  (IdleP2..4) because ORX registers animation names globally — the
  name follows the CHOSEN MINER, not the player slot.
- **Textures are 4x density** (256px tiles, 1024x256 creature strips,
  96px miner frames, 96x96 animation frames at scale 0.3125): object
  `Scale` and explicit physics part boxes are compensated so world
  sizes stay identical. Startup checks in rockrun.nim assert each
  object's world footprint — never change a Scale without preserving it.
- Amoeba renders as `AmoebaAnimSet` (seamless 4-frame looping strip,
  `FrameSize (256,256,0)`, scale 0.125) so adjacent cells merge and the
  growth pulsates; its texture generator uses periodic (integer
  frequency) fields so the tile wraps in both axes.
- Box2D bodies must never be deleted inside contact callbacks: ORX
  events arrive during physics steps; contacts are queued in
  contacts.nim and drained once per frame; `destroyedObjects`
  (world.nim) protects same-frame pairs.
- **Contact events are drained a frame AFTER the physics step**, so by
  the time a landing boulder is inspected the solver has already zeroed
  its velocity — every fall then looks like a gentle settle and no thud
  plays. contacts.snapshotSpeeds() records dynamic body speeds at the end
  of updateGame (physics steps at LOWER clock priority later in the same
  tick) and impact checks read that snapshot. Rock-on-rock impacts use
  the pair's closing speed with a shorter throttle and lower threshold.
- Core clock runs at ~display frequency (240Hz on the dev host) with a
  dt clamp; scripted tests use `TestClockMultiplier` instead of real
  seconds. The startup-test scenario is a declarative `TestAction`
  table in rockrun.nim.
- Never create *and* delete a sound in the same tick: miniaudio's async
  loader thread races and crashes (observed in the audio job worker).
  Startup sound checks therefore validate config keys + file existence.
- `orxDisplay_SetFullScreen(true)` reuses the 720p window size; native
  desktop fullscreen needs `setVideoMode` with the monitor default mode.
  Viewports default to RelativeSize (1,1) so they follow the window while
  the cameras keep their fixed 1280x720 frustums.

## Start screen, credits and music

- Start screen (`src/menu.nim`, config `MenuSystem`/`CreditsSystem`)
  renders in the HUD viewport at z=-1.05..-1.2: logo, four miner cards
  driven by `gs.joined`/`gs.character`, pulsing prompt. `gs.joined` and
  `gs.character` are the single source of truth (no `joinedPlayers`).
- Per-slot picker inputs: `PickPrev`/`PickNext` plus P2..P4 variants
  (bumpers; Q/E, `,`/`.`, U/O, `[`/`]` or numpad 7/9). Picking also joins the slot.
  P4 movement also binds TGFH for laptops without a numpad; fullscreen
  is F11 and screenshot F12 (F/H were reassigned to P4).
  `world.applyCharacter` swaps the AnimationSet on a live hero.
- Music (`src/music.nim`): MenuMusic + GameMusic..GameMusic5, one track
  per cave, switched by phase/cave in updateMusic(). All Kevin MacLeod
  (incompetech.com) CC-BY 4.0; the Credits screen (C / controller X)
  lists every used title + license line, and startup checks assert each
  title appears in a credit line (incompetech FAQ requirement for games).

## Multiplayer (merged into main as of 1.1.0)

- Local coop (1–4 players, lobby join, per-player lives/respawn, shared
  quota, group camera) lives on `main`; plan and background in
  `docs/MULTIPLAYER.md` (race mode is future work).
- Architecture: heroes are `Player` records in `world.players`
  (world.nim); movement/contacts attribute dig/collect/death to the
  touching hero via `playerObj()`/`playerOf()`.
- Rule: the single-player startup test must stay green after every
  change; a second scripted scenario (`--startup-test-mp`, `nimble
  test_mp`) covers multiplayer behavior.

## Conventions

- Nim 2.x, full-module imports; `##` doc comments under proc
  signatures; game state flows through `gs` (game.nim), ORX objects
  through world.nim, side effects belong to the module owning the
  cause; public APIs marked `*`; keep physics/config-driven settings
  in the ini, not hard-coded.
- `nimble test` and `python3 tools/genlevels.py` per AGENTS.md;
  the startup test is the primary regression suite.
