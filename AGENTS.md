# AGENTS.md

## Project

Rockrun is a physics-driven Boulder Dash successor written in Nim 2.2+ on
the Norx wrapper (ORX 1.17 game engine, Box2D/LiquidFun physics). It is
played with keyboard or an SDL-compatible game controller, has local
co-op for 1–4 players, a start screen with per-controller miner picker, a
credits screen, a looping Kevin MacLeod track per cave, SFX, particle/FX
juice, a scroll-following group camera, resolution-independent rendering
from 720p to 4K and ten caves.

## Layout

- `src/rockrun.nim` — main module: bootstrap, resolution/fullscreen
  setup, game loop, phase machine (lobby/start screen, intro, countdown,
  playing, complete, game over), camera, pause, crash-sound snapshot,
  startup checks and the declarative `TestAction` startup test script.
- `src/game.nim` — run state singleton `gs` (score/lives/quota/timers/
  phases/joined/character roster) and tuning constants (`HoldMass`,
  `ThudMinSpeed`, `ClinkMinSpeed`, intervals, `CharacterNames`). No ORX
  object knowledge; freely importable.
- `src/world.nim` — owns ORX objects: level parsing, spawning/teardown
  (heroes as per-player `Player` records), digging, collecting, building,
  amoeba cells, tombstone set for same-frame deletions, `applyCharacter`.
- `src/contacts.nim` — PHYSICS contact event queue and rules. ORX events
  arrive during Box2D steps, so bodies are never mutated there; contacts
  are drained once per frame afterwards. Owns crush logic
  (`heroCrush`/`heroCrushTest`), impact-speed snapshots
  (`snapshotSpeeds`) and impact sound selection.
- `src/movement.nim` — per-player input (keyboard + d-pad + analog axes),
  velocity control and the idle/run/dig animation state machine living on
  each `Player` record; calls `world.digAround`. Animation names follow
  the chosen miner, not the slot.
- `src/creatures.nim` — fireflies/butterflies: corner-aware steering at
  cell centers against a static occupancy map (walls + live sand), daze
  when dug out, boulder-crush detection and 3x3 blasts.
- `src/amoeba.nim` — amoeba growth ticks, enclosure-to-diamonds and
  overgrowth-to-boulders.
- `src/menu.nim` — start screen + per-controller character picker +
  credits screen (HUD-viewport objects `MenuSystem`/`CreditsSystem`).
- `src/music.nim` — menu and per-cave looping tracks (`MenuMusic`,
  `GameMusic..GameMusic5`), switched by phase/cave.
- `src/ui.nim` — HUD text objects and transient centered messages (hidden
  behind the start screen).
- `src/screenshots.nim` — PNG capture helper.
- `src/netproto.nim` — the network wire protocol (pure Nim, no ORX/ENet):
  tagged little-endian messages, int16 fixed-point positions, encode/
  decode for hello/welcome/terrain/event/input/state/bye.
- `src/net.nim` — ENet transport + host-authoritative sessions
  (`--host [PORT]` listen server, `--connect HOST[:PORT]` client). A
  client never simulates: it sends input and renders snapshots.
- `tools/test_net.sh` — loopback host+client smoke test (`nimble
  test_net`).
- `tools/genassets.py` — deterministic procedural textures (4× density),
  miner strips, creature/amoeba strips, menu art and all synthesized
  sounds (rock thuds, clinks, blasts, beeps); also writes
  `assets/miners.png`.
- `tools/genlevels.py` — deterministic seeded cave generator; writes
  `data/config/levels.ini` (included by `rockrun.ini`). Ten caves
  (`level1`..`level10`); `world.validateLevels` checks them at startup,
  including a flood-fill from the spawn so no gem, exit or creature can
  be sealed off behind steel or brick.
- `website/server/` — the homepage server (`rockrunwebsite.nim` + nimble
  file); `website/rockrunwebsite` binary is gitignored.
- `data/config/` — all ORX config: physics bodies, FX, input, viewports,
  HUD, start/credits screens, sounds/music, levels, plus `test.ini`
  overrides for automated runs.
- `data/ASSETS.md` — full asset provenance and licenses.
- `docs/MULTIPLAYER.md` — co-op design as implemented + race-mode plan.
- `assets/` — supplied crew/logo artwork, app icon, preview gallery
  (`assets/index.html`).
- `website/` — the standalone homepage served at https://www.rockrun.win:
  `index.html`, `rockrun.css`, `assets/`, plus `server/rockrunwebsite.nim`
  (a Nim + MummyX HTTP server), `Dockerfile` and `docker-compose.yml`. See
  "Homepage (www.rockrun.win)" below.

## Homepage (www.rockrun.win)

The homepage is live (since 2026-12-29) as a container on `wowbagger`,
deployed the same way ktd2 (`www.krampe.se`) is: a small server in the site
repo that serves the static site and can grow server-side features (release
feed, counters, newsletter) later. It is written in Nim on **MummyX**
(`github.com/gokr/mummy`, the fork of guzba/mummy with SSE/uploads/taskpools
that Tankfeud and NimCP also use).

| File | Role |
|---|---|
| `website/index.html`, `rockrun.css`, `assets/` | the static site |
| `website/releases.html` | release notes, **generated** from `CHANGELOG.md` |
| `tools/genwebsite.py` | writes `releases.html` + stamps the version into `index.html` |
| `website/server/rockrunwebsite.nim` | the server (see below) |
| `website/server/rockrunwebsite.nimble` | pins MummyX by git commit |
| `website/Dockerfile` | image build (build context is `website/` only) |
| `website/docker-compose.yml` | project `rockrun-website`, host port `18094` |

**Server** (`website/server/rockrunwebsite.nim`):

- `GET/HEAD /**` serves `STATIC_DIR` (default `public`): `..`/`.` segments are
  rejected outright, Content-Type comes from a small explicit table (`.webp`,
  `.ogg`, `.ttf` are covered), HTML is `Cache-Control: no-cache`, everything
  else `public, max-age=3600` (the asset names carry no content hash, so no
  `immutable`).
- `GET/HEAD /healthz` → `{"status":"ok"}`; `/api/*` is reserved and 404s until
  a feature is added. Put new server-side features under `/api/` in this file.
- `--healthcheck` performs a real loopback `GET /healthz` and exits 0/1; that
  is the container `HEALTHCHECK` (the runtime image has no curl). Mummy's
  status line has **no reason phrase** (`HTTP/1.1 200`), so compare the code
  token, not `" 200 "`.
- Env: `PORT` (8080), `HOST` (0.0.0.0 — Caddy reaches the container through
  `host.docker.internal`, a loopback bind returns 502), `STATIC_DIR`
  (`/app/public` in the image).
- Security headers match ktd2 (`X-Content-Type-Options`, `X-Frame-Options`,
  `Referrer-Policy`); HSTS comes from Caddy.

**Release page and version:** `website/releases.html` mirrors `CHANGELOG.md`
(every version, newest first, with the GitHub release/compare links) and
`website/index.html` shows the current version in
`<strong id="version">`. Both are produced by `tools/genwebsite.py`, never
edited by hand: it reads the version from `rockrun.nimble` and the release
sections (not `[Unreleased]`) from `CHANGELOG.md`, so the site cannot drift
from what shipped. Run `python3 tools/genwebsite.py` after bumping the
version / writing the changelog section (the release checklist in
`docs/RELEASING.md` does) and `python3 tools/genwebsite.py --check` to
verify; the commit carries the regenerated HTML, which is also what the
Docker `COPY` ships.

**Dependency gotcha:** MummyX is not in nimble's package directory (which only
lists upstream `guzba/mummy` 0.4.5), so `requires "mummy >= 0.4.6"` would
silently resolve to the wrong package. The nimble file pins the git URL and
commit instead; the Dockerfile installs from it.

**Local development:**

```bash
cd website/server && nimble build      # resolves mummyx from the pinned URL
STATIC_DIR=.. ./rockrunwebsite         # http://localhost:8080
# or, exactly as the image builds it:
cd website && docker build -t rockrun-website-web:local .
```

**Deploy** (Arcane project `rockrun-website`, GitOps sync `rockrun-website`,
repo `gokr/rockrun`, branch `main`, `composePath`
`website/docker-compose.yml`, `syncDirectory: true`):

```bash
arcane-cli gitops sync rockrun-website        # pull the pushed commit
arcane-cli projects build rockrun-website     # a sync alone never rebuilds!
arcane-cli projects redeploy rockrun-website --yes
curl -fsS --max-time 20 https://www.rockrun.win/healthz
```

Or straight on the host, without pushing:

```bash
ssh wowbagger 'cd /opt/arcane/projects/rockrun-website && docker compose build && docker compose up -d'
```

The sync pulls `website/` into `/opt/arcane/projects/rockrun-website/` every
5 minutes (`autoSync`), but its automatic redeploy only runs `compose up -d`
and Compose never rebuilds an existing tag — hence the explicit build step
(the same rebuild gap roadslesstaken and ktd2 hit).

Gotchas:

- `syncDirectory` must be `true` (as with flatout-landing, `false` syncs only
  the compose file and `build:` fails with `dockerfile not found`). Create the
  sync with the raw API — `arcane-cli gitops create` has no flag for it, and a
  POST carrying `preDeployTimeoutSec` or `backupOnSave` is rejected with 400.
  The full body is in `gokr/wowbagger` `AGENTS.md` ("Rockrun Website").
- The repo is registered in Arcane as `rockrun` with `authType: none` (public
  repo, no stored token).
- `website/server/rockrunwebsite` (the local build binary) is gitignored.

**Host side** (`gokr/wowbagger` holds the authoritative operational notes):

- Caddy terminates TLS for `www.rockrun.win` → `host.docker.internal:18094`
  and redirects the apex `rockrun.win` → `https://www.rockrun.win` (301).
- DNS in Cloudflare: `www` CNAME to `wowbagger.krampe.se`, apex `A` to
  `159.195.108.207`, both **DNS only** (the orange-cloud proxy would break
  Caddy's ACME HTTP-01 challenge); no AAAA.
- `18094` is in the `DOCKER-USER` ipv4 drop rule and in
  `/usr/local/sbin/ip6-guard.sh` (persisted with `netfilter-persistent save`).

## Build

Norx is expected at `~/tankfeud/norx` (override with `NORX_DIR`). ORX libs
must be built in `orx/code/lib/dynamic`.

```bash
nim c -o:rockrun src/rockrun.nim   # debug -> liborxd
nimble release                     # release -> liborx
```

`config.nims` asserts both locations exist at compile time and is
platform-aware (Windows links `orx.dll` explicitly). The debug binary
`./rockrun` is gitignored; never commit it.

## Verify

Always run the in-engine scripted tests after changes (they play the game
and write screenshots to `./screenshots/`):

```bash
nimble test        # ./rockrun -c test.ini --startup-test true
nimble test_mp     # ./rockrun -c test.ini --startup-test-mp true
```

Never run the test WITHOUT `-c test.ini`: with VSync on, compositor throttling
in automated environments can starve present events and hang the renderer in
`poll()` forever (observed on XWayland host).

Also re-generate after changing the generators, and verify determinism:

```bash
python3 tools/genlevels.py   # data/config/levels.ini
python3 tools/genassets.py   # data/texture, data/sound, assets/miners.png
python3 tools/genwebsite.py  # website/releases.html + version in index.html
```

## Release and distribution

Version lives in `rockrun.nimble`; `CHANGELOG.md` follows Keep a Changelog
and is derived from git history. The full checklist (version bump, test
suites, packages, tag, GitHub release, itch.io) is in
[`docs/RELEASING.md`](docs/RELEASING.md). Distribution scripts (adapted from
Tankfeud): `makelinux.sh` (AppImage, needs `appimagetool`),
`makewindows.sh` (Windows zip via Vagrant VM + `scripts/*.bat`),
`makemac.sh` (DMG, run on macOS), `publish.sh gokra/rockrun` (itch.io via
`butler`; credentials live in `~/.config/itch/butler_creds`, the game
must already exist on itch under that target).

## Dev tooling

- `orx_docs` / `orx_ini_validate` — the ORX/Norx Niffler plugin component
  (`niffler-orx`, installed in the harness): version-matched lookup across
  the local norx wrapper, ORX source/doxygen and the DokuWiki, and an ORX
  config linter (section refs, animation mapping/transitions, FX slots,
  asset files, level tables). Run the linter after editing
  `data/config/*.ini`. Skills `orx-dev` and `rockrun-dev` ship with the
  plugin and are mirrored in `.pi/skills/rockrun-dev/SKILL.md`.
- `.pi/extensions/rockrun-test.ts` — pi tool `rockrun_test`: builds the
  game, runs the startup test and reports verdicts plus fresh screenshots.

## Conventions and hard-won facts

- ORX config: `#` is the LIST separator, `"..."` starts a BLOCK literal;
  `@file@` includes; `a ~ b` is a random range. Per-row level data uses
  one key per row (`Row0 = "..."`).
- ORX needs the ini named after the executable: keep `rockrun.ini` in sync
  with `bin = "rockrun"`.
- Text objects need `Graphic = @`, `Text = @`, `Font = GameFont` and
  `Locale = false`; fonts live in `data/font`.
- Pure coordinates: 1 pixel = 1 world unit; physics `DimensionRatio 0.01`;
  one cell = 32 units; logical layout fixed at 1280×720.
- **Resolution independence**: viewports cover the real window (default
  RelativeSize 1,1) and ORX scales the fixed 1280×720 camera frustums to
  it, so world units, speeds and collisions never change. `F` toggles
  between the saved window size and the monitor's native desktop mode —
  ORX's `orxDisplay_SetFullScreen(true)` would reuse the 720p window, so
  native fullscreen goes through `setVideoMode` with the default mode
  (`src/rockrun.nim: applyFullscreenDesktop`). Startup flags:
  `--resolution WxH`, `--fullscreen`.
- **Artwork is 4× density**: 256px tiles, 1024×256 creature/amoeba strips,
  96×96 miner frames rendered at scale 0.3125. Object scales and explicit
  physics part boxes are compensated so world sizes stay identical; the
  startup check asserts every object's world footprint. Never change a
  `Scale` without preserving `pixels × scale`.
- Static cells (dirt/wall) have full 32px bodies forming a lattice;
  dynamic entities are SMALLER than the cell (hero box 26.25px, boulder
  r=16, gem 22px) — full-size dynamic bodies wedge into the lattice.
- Sand is two-tier: 32px blocks silently refine into sixteen 8px grains
  (`SubGrid = 4`/`SubBlock` in world.nim) near the player. Grains are
  tracked in a flat `fineGrains` seq with per-cell `grainCounts`; they
  stay static until a boulder touches them (`world.activateGrainColumn`).
- The hero has `CustomGravity = (0, 0, 0)` (classic BD anti-gravity). Dig
  happens by direction-aware proximity (`world.digAround`), floors require
  a downward input.
- ORX anim links: a `.` prefix on a link destination (`Dig-> = .Idle`)
  means IMMEDIATE_CUT; with it ORX's `setCurrentAnim` returns success but
  the animation is cut to the target on the same frame, so the Dig swing
  was never displayed. `movement.animSawDig` now checks `getCurrentAnim()`
  for "Dig", so the startup test catches a regression.
- ORX animations: the OBJECT key is `AnimationSet`; the set lists
  `StartAnimList = Idle # Run # Dig` with `Name = Section` mappings to
  sections carrying Texture/KeyDuration, transitions like `Dig-> = .Idle`.
  Animation names are global in ORX, so Finn uses `Idle/Run/Dig` and the
  other miners use `IdleP2..4` etc. — the name follows the chosen miner.
- Amoeba renders through `AmoebaAnimSet` (seamless full-bleed 4-frame
  looping strip, `FrameSize (256,256,0)`, scale 0.125) so adjoining cells
  merge and the growth pulsates; the generator uses periodic integer
  frequency fields for the wrap.
- HUD, start screen and credits live in the `HudViewport` /
  `HudCamera` camera-space layer (positions in 1280×720 logical units;
  menu objects between z=-1.05 and -1.3, HUD messages at z=-1.5). A
  second HUD viewport once rendered the world twice.
- Box2D bodies must never be deleted from inside contact callbacks; ORX
  events arrive during physics steps. Contacts are queued in
  contacts.nim and drained once per frame; `destroyedObjects` in
  world.nim protects same-frame pairs.
- **Contact events are drained a frame AFTER the physics step**: the
  solver has already zeroed a landing body's velocity, so impact checks
  read `contacts.snapshotSpeeds()` sampled at the end of `updateGame`
  (physics steps at LOWER clock priority in the same tick). Rock-on-rock
  impacts use the pair's closing speed with a shorter throttle.
- **Crush rule** (classic BD): only a boulder coming down onto the hero
  from above can crush; sideways contact merely pushes. Fast arrivals are
  judged by momentum (`mass × closing > CrushMomentum`), slow settlements
  by weight (`mass > HoldMass`); `HoldMass = 2.2` means only
  `BoulderHuge` crushes. The startup check asserts both directions and the
  four configured masses.
- **Sound**: never create and delete a sound in the same tick — miniaudio's
  async loader thread races and crashes. Startup sound checks validate
  config keys + file existence. Impact sounds: `LandSound/2/3` cycle for
  pebbles/classic boulders, `HeavyLandSound` for big/huge (by mass),
  `ClinkSound` for gems; threshold `ThudMinSpeed = 190` (~1.5 cells; a
  one-cell drop lands at ~255 units/s).
- Core clock is tied to 60Hz via `[Clock] MainClockFrequency` so the sim
  advances in real time; the display-refresh default made heavy caves
  run in slow motion. Scripted tests use `TestClockMultiplier`.
- Music is Kevin MacLeod (incompetech.com), CC-BY 4.0. Every used track
  must keep its credit line on the Credits screen (`CreditsMusicLine1..6`)
  and the startup check asserts each title is credited and each file
  exists.

## Gameplay / multiplayer notes

- Lobby is the start screen (`phModeSelect`): `menu.handleLobby` handles
  joins (movement keys or controller Start), the per-slot character
  picker (bumpers / Q,E / `,`. / U,O / `[`,`]` / numpad 7,9) and the credits screen
  (`C` / controller X). `gs.joined` and `gs.character` are the single
  source of truth. Enter / A starts the run.
- Co-op: shared diamond quota, any player can finish the cave; per-player
  lives respawn at the nearest free spawn cell with invulnerability (no
  cave reload); run lives persist across caves (`gs.runLives`).
- Heroes are `Player` records: spawn cell, input set, character, animation
  state, lives, respawn/invulnerability timers. Players collide with each
  other (`PlayerPart CheckMask 0xFFFF`).
- Camera frames the active hero group: centroid follow with zoom-out
  (`orxCamera_SetFrustum`), never zooms in, clamped to cave bounds.
- Humans are Finn, Gus, Ruby and Ottoe (in character-slot order 0..3).

## Coding style

- Nim 2.x, full-module imports; `##` doc comments under proc signatures.
- Game state flows through `gs` (game.nim); ORX objects through world.nim;
  side effects (sound/fx/text) are the job of the module owning the cause.
- Public APIs marked `*`; keep physics/config-driven settings in the ini
  rather than hard-coded where feasible.
- Startup tests must stay green and are the primary regression suite;
  new rules get a startup check or a `TestAction` scenario action.
