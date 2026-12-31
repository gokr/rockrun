## Rockrun - a physics-based Boulder Dash successor built with Norx.
##
## Boulders, gems, dirt, walls and the player are all Box2D bodies driven
## by the ORX physics plugin. Digging, collecting, crushing, pushing and
## falling all emerge from the simulation; the game logic only listens to
## contact events and nudges the player.
##
## Controls (keyboard and any SDL-recognized game controller):
##   Move      - WASD / arrow keys / d-pad / left stick
##   Pause     - Space / Start
##   Retry     - R / Y
##   Quit      - Esc / Back
import os
import math
import strformat
import strutils
import sequtils
import options
import times

import norx
import game
import world
import contacts
import creatures
import amoeba
import movement
import ui
import menu
import music
import screenshots
import net
import netproto

const
  StartupTestFrameCount = 5

type
  TestActionKind* = enum
    taMove
    taSpawnBoulder
    taBoulderFell
    taSpawnGem
    taSpawnCreature
    taExplodeCreature
    taCheckBlastGems
    taCheckPatrol
    taCheckBlock
    taCheckAmoeba
    taCheckAmoebaDiamonds
    taCheckFireflyHurts
    taCheckThud
    taFakeQuota
    taTeleport
    taKillPlayer
    taCheckRespawn
    taCaptureCoop
    taCheckCoop
    taCaptureCoopApproach
    taGiveBomb
    taPlantBomb
    taCheckBomb
    taCheckFacing
    taCheckGrowFx
    taCaptureCollected
    taScreenshot
    taFinish

  TestAction* = object
    ## One scripted scenario step, executed when test.time reaches `at`.
    at*: float32
    kind*: TestActionKind
    player*: int ## player index for per-player actions (default 0)
    dx*, dy*: float32
    duration*: float32
    cx*, cy*: int
    config*: string

  TestScript = object
    ## Scripted in-engine verification used with --startup-test.
    active: bool
    mp: bool ## multiplayer variant (--startup-test-mp)
    time: float32
    boulder: ptr orxOBJECT
    boulderSpawnY: float32
    boulderFellBy: float32 ## captured while the boulder is still alive
    spawnedCreature: ptr orxOBJECT
    explodedGemCount: int ## diamonds from the butterfly explosion
    fireflyGemCount: int ## diamonds from the firefly explosion (none)
    gemsBeforeBlast: int ## gem count before the scripted detonations
    blastGemsSeen: int ## gems the detonations actually added
    blastMeasured: bool ## the blast gem metric is frozen (see taCheckBlastGems)
    butterflyCellHasGem: bool ## the butterfly's own cell became a diamond
    amoebaCells: int ## live amoeba cells when checked
    amoebaDiamonds: int ## diamonds the butterfly-induced crystallisation made
    amoebaLeft: int ## live amoeba cells after the colony crystallised
    fireflyHurtHero: bool ## a hero standing in the firefly blast died
    coopX: seq[float32] ## co-op boulder x samples (start, after one, after two)
    coopApproachX: float32 ## hero x after walking up to the rock from afar
    bombState: seq[string] ## bomb test observations
    bombX*, bombY*: int ## cell the test bomb was planted in
    facingLeftOk*, facingRightOk: bool ## hero mirrored correctly per direction
    collectedBeforeExit: int
    creatureSpawns: seq[orxVECTOR]
    moveUntil: array[4, float32]
    respawned: array[4, bool]
    collectedMid: int
    creaturePath: seq[float32]
    creatureLastPos: seq[orxVECTOR]
    exitTeleported: bool
    completed: bool
    failures: seq[string]

const
  ## Cells a creature explosion affects: the classic 3x3 block.
  BlastCells = 9
  ## The startup test scenario: gravity drop, scripted dig/collect run,
  ## creature explosion regression, exit completion into cave 2.
  Scenario: seq[TestAction] = @[
    TestAction(at: 1.0, kind: taSpawnBoulder, cx: 30, cy: 2),
    # Rock-on-rock thud: one boulder drops onto another that has already
    # settled on the dirt below. They must NOT be spawned in the same
    # frame - identical spawn heights fall in parallel and never touch.
    TestAction(at: 1.0, kind: taSpawnBoulder, cx: 31, cy: 6, config: "pair"),
    TestAction(at: 1.5, kind: taSpawnBoulder, cx: 31, cy: 2, config: "pair"),
    TestAction(at: 1.2, kind: taMove, dx: 1.0, dy: 0.0, duration: 6.3),
    TestAction(at: 2.5, kind: taSpawnGem, cx: 14, cy: 2),
    # A single rock dropping to the cave floor DURING play: the first
    # spawn lands during the cave intro, where contacts are ignored, so
    # the floor-thud branch needs its own drop.
    TestAction(at: 2.6, kind: taSpawnBoulder, cx: 10, cy: 12,
               config: "floor"),
    TestAction(at: 3.0, kind: taBoulderFell),
    TestAction(at: 3.0, kind: taCheckThud),
    TestAction(at: 3.0, kind: taScreenshot),
    # No wall on the right here: repeated right turns used to spin in place.
    TestAction(at: 3.1, kind: taSpawnCreature, config: "Butterfly", cx: 12, cy: 12),
    TestAction(at: 4.1, kind: taCheckPatrol),
    # Butterfly blast in the lower gallery.
    TestAction(at: 6.4, kind: taSpawnCreature, config: "Butterfly",
               cx: 31, cy: 15),
    TestAction(at: 6.4, kind: taExplodeCreature),
    # Firefly blast far away (so the two 3x3 blast zones do not overlap):
    # leaves empty space behind, no diamonds.
    TestAction(at: 6.5, kind: taSpawnCreature, config: "Firefly",
               cx: 13, cy: 13),
    TestAction(at: 6.5, kind: taExplodeCreature),
    # Butterfly blast next to brick walls: the bricks are wrecked.
    TestAction(at: 6.6, kind: taSpawnCreature, config: "Butterfly",
               cx: 28, cy: 12),
    TestAction(at: 6.6, kind: taExplodeCreature),
    # Butterfly blast next to steel: steel is indestructible.
    TestAction(at: 6.7, kind: taSpawnCreature, config: "Butterfly",
               cx: 22, cy: 9),
    TestAction(at: 6.7, kind: taExplodeCreature),
    TestAction(at: 7.0, kind: taCheckBlastGems, cx: 31, cy: 15),
    # The firefly's blast is 5x5 (radius 2), so this brick two cells away
    # from the firefly at (13,13) is wrecked - a 3x3 blast left it alone.
    TestAction(at: 7.2, kind: taCheckBlock, cx: 11, cy: 15, config: "cbNone"),
    TestAction(at: 7.2, kind: taCheckBlock, cx: 29, cy: 12, config: "cbNone"),
    TestAction(at: 7.3, kind: taCheckBlock, cx: 22, cy: 9, config: "cbNone"),
    TestAction(at: 7.4, kind: taCheckBlock, cx: 21, cy: 9, config: "cbSteel"),
    TestAction(at: 7.5, kind: taCheckAmoeba),
    TestAction(at: 7.52, kind: taCheckGrowFx),

    # A butterfly exploding next to the slime crystallises the whole
    # colony into diamonds (classic Boulder Dash rule).
    TestAction(at: 7.6, kind: taSpawnCreature, config: "Butterfly",
               cx: 10, cy: 16),
    TestAction(at: 7.6, kind: taExplodeCreature),
    TestAction(at: 7.9, kind: taCheckAmoebaDiamonds),
    # A firefly blast is lethal: drop one on the hero and detonate it.
    TestAction(at: 7.95, kind: taSpawnCreature, config: "Firefly",
               cx: -1, cy: -1),
    TestAction(at: 7.95, kind: taExplodeCreature),
    TestAction(at: 8.05, kind: taCheckFireflyHurts),
    TestAction(at: 8.1, kind: taScreenshot),
    # Bomb: give one, plant it where the hero stands (35,19), step clear so
    # the blast does not kill the hero, then let the (shortened) fuse burn.
    # The cave is completed right after, and the fuse stops ticking once we
    # leave phPlaying - hence the 0.3 s fuse here.
    TestAction(at: 8.2, kind: taGiveBomb, player: 0),
    TestAction(at: 8.25, kind: taPlantBomb, player: 0),
    TestAction(at: 8.3, kind: taTeleport, cx: 20, cy: 2),
    TestAction(at: 8.7, kind: taCheckBomb),
    TestAction(at: 8.8, kind: taFakeQuota),
    # Facing: walk left (sprite mirrors), then right (it un-mirrors), then
    # keep walking right into the exit to finish the cave.
    TestAction(at: 8.92, kind: taTeleport, cx: 35, cy: 19),
    TestAction(at: 8.95, kind: taMove, dx: -1.0, dy: 0.0, duration: 0.7),
    TestAction(at: 9.7, kind: taCheckFacing, dx: -1.0),
    TestAction(at: 9.75, kind: taMove, dx: 1.0, dy: 0.0, duration: 4.0),
    TestAction(at: 9.9, kind: taCheckFacing, dx: 1.0),
    TestAction(at: 10.6, kind: taScreenshot),
    # Later than before: the facing walk added ~1.5 s before the exit, so
    # give cave 2 the same observation window it used to have.
    TestAction(at: 15.5, kind: taFinish)
  ]

const
  ## Multiplayer variant (--startup-test-mp): two heroes dig, P2 dies and
  ## respawns, P1 completes the cave (coop finish).
  ScenarioMp: seq[TestAction] = @[
    # Co-op boulder (level 1, cell (10,13)): one hero alone cannot move
    # it, two together can. Done first - the scenario finishes the cave at
    # ~7 s and moves on to level 2, which has no co-op boulder.
    TestAction(at: 0.6, kind: taCaptureCoop),
    # Walk up to the rock from three cells away: the hero must close the
    # distance (the "blocked at any distance" bug froze it far away).
    TestAction(at: 0.7, kind: taTeleport, player: 0, cx: 21, cy: 18),
    TestAction(at: 0.7, kind: taMove, player: 0, dx: 1.0, dy: 0.0,
               duration: 1.5),
    TestAction(at: 2.3, kind: taCaptureCoopApproach),
    TestAction(at: 2.3, kind: taCaptureCoop),
    # Second hero lines up BEHIND the first (heroes collide, so they can
    # never stand in the same cell - exactly how co-op pushing happens).
    # The first hero keeps pushing too: both hands must be on the rock.
    TestAction(at: 2.4, kind: taTeleport, player: 1, cx: 22, cy: 18),
    TestAction(at: 2.4, kind: taMove, player: 1, dx: 1.0, dy: 0.0,
               duration: 1.5),
    TestAction(at: 2.4, kind: taMove, player: 0, dx: 1.0, dy: 0.0,
               duration: 1.5),
    TestAction(at: 4.0, kind: taCaptureCoop),
    TestAction(at: 4.1, kind: taCheckCoop),
    # Back to the spawn pocket for the rest of the scenario.
    TestAction(at: 4.2, kind: taTeleport, player: 0, cx: 2, cy: 2),
    TestAction(at: 4.2, kind: taTeleport, player: 1, cx: 4, cy: 2),
    TestAction(at: 5.0, kind: taMove, player: 0, dx: 1.0, dy: 0.0,
               duration: 3.0),
    TestAction(at: 5.0, kind: taMove, player: 1, dx: 1.0, dy: 0.0,
               duration: 3.0),
    TestAction(at: 5.2, kind: taSpawnGem, player: 1),
    TestAction(at: 7.0, kind: taCaptureCollected),
    TestAction(at: 7.5, kind: taScreenshot),
    TestAction(at: 8.0, kind: taKillPlayer, player: 1),
    TestAction(at: 10.0, kind: taCheckRespawn, player: 1),
    TestAction(at: 10.0, kind: taScreenshot),
    TestAction(at: 10.5, kind: taFakeQuota),
    TestAction(at: 11.0, kind: taTeleport, player: 0, cx: 35, cy: 19),
    TestAction(at: 11.0, kind: taMove, player: 0, dx: 1.0, dy: 0.0,
               duration: 3.0),
    TestAction(at: 16.0, kind: taFinish)
  ]

var
  scenarioIndex = 0
  testScenario: seq[TestAction]

var
  mainViewport, hudViewport: ptr orxVIEWPORT
  mainCamera: ptr orxCAMERA
  cameraHalfW, cameraHalfH: float32
  cameraNear, cameraFar: float32
  coreClock: ptr orxCLOCK
  audioObject: ptr orxOBJECT
  startupFrames: int
  initializationSucceeded = false
  test: TestScript

proc testCheck(condition: bool; message: string) =
  if not condition:
    test.failures.add(message)
    echo "Rockrun test failed: ", message

proc runFinalChecks() =
  testCheck(test.boulder != nil, "startup boulder was not spawned")
  testCheck(test.boulderFellBy > 100.0,
    fmt"startup boulder fell only {test.boulderFellBy:.1} units")
  testCheck(gs.dirtDug >= 6,
    fmt"player dug only {gs.dirtDug} sand blocks")
  testCheck(test.collectedBeforeExit >= 1,
    "player did not collect the corridor diamond")
  testCheck(gs.score >= gs.diamondScore,
    fmt"score too low for a diamond pickup: {gs.score}")
  testCheck(movement.animSawDig,
    "the dig swing animation never triggered while digging")
  # A butterfly's 3x3 blast turns the surrounding cells into diamonds;
  # a cell already holding something (a boulder or gem) is left alone,
  # hence the range rather than an exact 9.
  testCheck(test.explodedGemCount >= 6 and test.explodedGemCount <= BlastCells,
    fmt"butterfly explosion queued {test.explodedGemCount} diamonds " &
    fmt"(expected 6..{BlastCells})")
  testCheck(test.blastGemsSeen == test.explodedGemCount,
    fmt"only {test.blastGemsSeen} of {test.explodedGemCount} queued " &
    "blast diamonds appeared")
  testCheck(test.butterflyCellHasGem,
    "the butterfly's own cell did not become a diamond")
  testCheck(test.amoebaCells > 0,
    "the amoeba did not survive in cave 1")
  testCheck(test.fireflyGemCount == 0,
    fmt"firefly explosion spawned {test.fireflyGemCount} gems (expected none)")
  testCheck(test.amoebaDiamonds >= 3,
    fmt"butterfly blast turned only {test.amoebaDiamonds} amoeba cells " &
    "into diamonds")
  testCheck(test.completed,
    "player could not complete the cave through the exit")
  var creaturesMoved = false
  for i, creature in creatures.creatures:
    if i < test.creatureSpawns.len and creature.obj != nil:
      let position = creature.obj.getWorldPosition()
      if hypot(position.fX - test.creatureSpawns[i].fX,
               position.fY - test.creatureSpawns[i].fY) > 10.0:
        creaturesMoved = true
  testCheck(creaturesMoved,
    "cave-2 creatures did not move (wall-hugging steering stuck?)")
  var creatureTravel = 0.0
  for length in test.creaturePath:
    creatureTravel += length
  testCheck(creatureTravel > 200.0,
    fmt"cave-2 creatures barely moved ({creatureTravel:.0f}px total)")
  testCheck(gs.levelIndex == 1,
    fmt"the second cave did not load (levelIndex={gs.levelIndex})")
  testCheck(gs.phase in {phIntro, phPlaying},
    fmt"unexpected phase after completing cave: {gs.phase}")
  var cameraPosition: orxVECTOR
  discard getPosition(mainCamera, addr cameraPosition)
  testCheck(abs(cameraPosition.fX) <= worldMaxX and
            abs(cameraPosition.fY) <= worldMaxY,
    "camera left the cave bounds")
  # Cave 2 is loaded and its creatures spawned: capture them.
  discard screenshots.takeScreenshot()
  if test.failures.len == 0:
    echo "Rockrun engine checks passed"
    echo "Rockrun completion checks passed"

proc runFinalChecksMp() =
  ## Final checks for the multiplayer variant.
  testCheck(world.players.len == 2,
    fmt"expected 2 players, got {world.players.len}")
  testCheck(gs.dirtDug >= 8,
    fmt"both heroes dug only {gs.dirtDug} sand blocks")
  testCheck(test.collectedMid >= 1,
    "P2 never collected a gem (attribution broken?)")
  testCheck(world.players[1].lives == 2,
    "P2 did not lose a life to the test kill")
  testCheck(not world.players[1].down, "P2 is down after one kill")
  testCheck(world.players[1].obj != nil, "P2 object missing after respawn")
  testCheck(test.respawned[1], "P2 did not respawn at the spawn cell")
  testCheck(test.completed,
    "P1 could not complete the cave through the exit")
  testCheck(cameraHalfW * 2.0 <= worldMaxX * 2.0 + 1.0 and
            cameraHalfH * 2.0 <= worldMaxY * 2.0 + 1.0,
    "camera zoomed past the cave bounds (void visible)")
  testCheck(gs.levelIndex == 1,
    fmt"the second cave did not load (levelIndex={gs.levelIndex})")
  if test.failures.len == 0:
    echo "Rockrun multiplayer checks passed"

var spinHookLogged = false
var perfFrames: int
var perfWall, perfLast, perfStart: float
let perfEnabled* = getEnv("ROCKRUN_FPS") != ""
  ## ROCKRUN_FPS=1 prints a one-line frame rate report every 2 seconds.
  ## Profiling hook: heavy caves are dominated by ORX's physics step, so
  ## this is the quickest way to see whether a config change helped.

var crushArmed = true
var amoebaArmed = true
var amoebaGrowArmed = true

const headlessBuild* = defined(headless)
  ## Built with -d:headless: links the ORX Dummy display/sound plugins and
  ## runs as a dedicated server (no window, no GL, no audio device).

let startupTest = "--startup-test" in commandLineParams()
let startupTestMp = "--startup-test-mp" in commandLineParams()

# Network options (see src/net.nim):
#   --host [PORT]          listen server; this process also plays slot 1
#   --connect HOST[:PORT]  join a host as a client
const DefaultNetPort = 7890

proc parseHostPort(spec: string; defaultPort: uint16):
    tuple[host: string; port: uint16] =
  ## Parses "host", "host:port" or ":port".
  result.host = spec
  result.port = defaultPort
  let colon = spec.rfind(':')
  if colon >= 0:
    result.host = spec[0 ..< colon]
    if colon + 1 < spec.len:
      try:
        result.port = uint16(parseInt(spec[colon + 1 .. ^1]))
      except ValueError:
        discard

proc requestedLevel(): int =
  ## --level N (1-based) starts the run on that cave; 0 = default (first).
  let params = commandLineParams()
  for i in 0 ..< params.len:
    if params[i] == "--level" and i + 1 < params.len:
      try:
        return max(0, parseInt(params[i + 1]) - 1)
      except ValueError:
        return 0
  result = 0

proc netHostSpec(): tuple[requested: bool; port: uint16] =
  let params = commandLineParams()
  for i in 0 ..< params.len:
    if params[i] == "--host":
      var port = DefaultNetPort.uint16
      if i + 1 < params.len and not params[i + 1].startsWith("--"):
        try:
          port = uint16(parseInt(params[i + 1]))
        except ValueError:
          discard
      return (true, port)
    if params[i].startsWith("--host="):
      var port = DefaultNetPort.uint16
      try:
        port = uint16(parseInt(params[i].split('=')[1]))
      except ValueError:
        discard
      return (true, port)
  (false, DefaultNetPort.uint16)

proc netServerSpec(): tuple[requested: bool; port: uint16] =
  ## --server [PORT]: run as a dedicated headless party server.
  let params = commandLineParams()
  for i in 0 ..< params.len:
    if params[i] == "--server":
      var port = DefaultNetPort.uint16
      if i + 1 < params.len and not params[i + 1].startsWith("--"):
        try:
          port = uint16(parseInt(params[i + 1]))
        except ValueError:
          discard
      return (true, port)
    if params[i].startsWith("--server="):
      var port = DefaultNetPort.uint16
      try:
        port = uint16(parseInt(params[i].split('=')[1]))
      except ValueError:
        discard
      return (true, port)
  (false, DefaultNetPort.uint16)

proc noSoundRequested(): bool =
  ## --no-sound: silence every effect and the music (also handy while
  ## developing).
  "--no-sound" in commandLineParams()

proc tokenSpec(): string =
  ## --token XXXX: host a party under a fixed token, or join with it.
  let params = commandLineParams()
  for i in 0 ..< params.len:
    if params[i] == "--token" and i + 1 < params.len:
      return params[i + 1]
    if params[i].startsWith("--token="):
      return params[i].split('=', 1)[1]
  ""

proc netClientSpec(): tuple[requested: bool; host: string; port: uint16] =
  let params = commandLineParams()
  for i in 0 ..< params.len:
    if params[i] == "--connect" and i + 1 < params.len:
      let parsed = parseHostPort(params[i + 1], DefaultNetPort.uint16)
      return (true, parsed.host, parsed.port)
  (false, "", DefaultNetPort.uint16)

proc setEnginePaused(paused: bool) =
  ## Freezes the physics simulation while our update callback (rendering,
  ## input, HUD) keeps running.
  ##
  ## NOTE: a CLOCK_MODIFIER_MULTIPLY of 0.0 is a NO-OP in ORX (0 means
  ## "modifier disabled"), so boulders kept falling while paused before.
  ## enableSimulation(false) really freezes the sim but still
  ## lets updateGame run, which is what we want for a pause menu.
  enableSimulation(not paused)

var
  windowedWidth: orxU32 = 1280
  windowedHeight: orxU32 = 720

proc captureWindowedSize() =
  ## Remembers the window size to restore when leaving fullscreen.
  var w, h: orxFLOAT
  if getScreenSize(addr w, addr h).isSuccess and w > 0 and h > 0:
    windowedWidth = orxU32(w)
    windowedHeight = orxU32(h)

proc desktopVideoMode(mode: var orxDISPLAY_VIDEO_MODE): bool =
  ## Fills `mode` with the current monitor's native desktop mode (the
  ## ORX default video mode), falling back to the current window size.
  if getVideoMode(orxU32_UNDEFINED, addr mode) != nil and
      mode.u32Width > 0 and mode.u32Height > 0:
    return true
  var w, h: orxFLOAT
  if getScreenSize(addr w, addr h).isSuccess and w > 0 and h > 0:
    mode.u32Width = orxU32(w)
    mode.u32Height = orxU32(h)
    mode.u32Depth = 0
    mode.u32RefreshRate = 0
    mode.bFullScreen = orxBOOL(0)
    return true
  result = false

proc applyFullscreenDesktop(): bool =
  ## Switches to fullscreen at the monitor's native resolution. ORX's
  ## SetFullScreen reuses the window size (720p on a 4K display); going
  ## through SetVideoMode with the default mode gives native pixels.
  var mode: orxDISPLAY_VIDEO_MODE
  if desktopVideoMode(mode):
    mode.bFullScreen = orxBOOL(1)
    if setVideoMode(addr mode).isSuccess:
      return true
  result = setFullScreen(true).isSuccess

proc applyWindowedMode(): bool =
  ## Restores the saved windowed size instead of leaving fullscreen at
  ## the monitor resolution.
  var mode: orxDISPLAY_VIDEO_MODE
  mode.u32Width = windowedWidth
  mode.u32Height = windowedHeight
  mode.u32Depth = 0
  mode.u32RefreshRate = 0
  mode.bFullScreen = orxBOOL(0)
  if windowedWidth > 0 and windowedHeight > 0 and
      setVideoMode(addr mode).isSuccess:
    return true
  result = setFullScreen(false).isSuccess

proc toggleFullscreen() =
  ## F toggles between the saved window and native desktop fullscreen.
  if isFullScreen().bool:
    if applyWindowedMode():
      echo "Display: windowed ", windowedWidth, "x", windowedHeight
  else:
    captureWindowedSize()
    if applyFullscreenDesktop():
      var w, h: orxFLOAT
      discard getScreenSize(addr w, addr h)
      echo "Display: fullscreen ", int(w), "x", int(h)

proc setupResolution() =
  ## Resolution independence: the logical layout stays 1280x720 world
  ## units while windows/fullscreen scale to the real display pixels.
  ## CLI: `--resolution WIDTHxHEIGHT` starts windowed at that size and
  ## `--fullscreen` starts at the monitor's native desktop mode.
  if pushSection("Display").isSuccess:
    let w = getU32("ScreenWidth")
    let h = getU32("ScreenHeight")
    if w > 0 and h > 0:
      windowedWidth = w
      windowedHeight = h
    discard popSection()
  var explicitWindowSize = false
  let params = commandLineParams()
  for i in 0 ..< params.len:
    if params[i] == "--resolution" and i + 1 < params.len:
      let parts = params[i + 1].split({'x', 'X'})
      if parts.len == 2:
        try:
          let w = parseInt(parts[0])
          let h = parseInt(parts[1])
          if w > 0 and h > 0:
            windowedWidth = orxU32(w)
            windowedHeight = orxU32(h)
            explicitWindowSize = true
        except ValueError:
          discard
  if explicitWindowSize and not isFullScreen().bool:
    discard applyWindowedMode()
  if isFullScreen().bool or "--fullscreen" in params:
    # Fullscreen always adopts the monitor's native mode, never 720p.
    discard applyFullscreenDesktop()
  else:
    captureWindowedSize()

proc showLevelIntro() =
  ui.showMessage(&"CAVE {gs.levelIndex + 1} - {gs.levelName}", IntroTime)
  ui.showSubMessage(&"Collect {gs.needed} diamonds", IntroTime)
  enterPhase(phIntro)

var
  countdownStep = 3

proc startCountdown() =
  ## Round-start beeps: 3, 2, 1, then a long final beep and GO. Every
  ## beat is CountdownBeat long (the first beat starts immediately, so
  ## the initial phase timer is overridden to one beat).
  countdownStep = 3
  ui.showMessage("3", CountdownBeat + 0.1)
  world.playSound(audioObject, "BeepSound")
  enterPhase(phCountdown)
  gs.phaseTimer = CountdownBeat

proc reloadLevel() =
  creatures.clearCreatures()
  if world.loadWorld(gs.levelIndex):
    creatures.spawnPending()
    amoeba.resetAmoeba()
    # A host owns the cave: tell the clients which one and resend terrain.
    net.hostLevelChanged()
    if test.active and gs.levelIndex == 1:
      # Record cave-2 creature positions so the test can verify they
      # actually move (wall-hugging steering).
      test.creatureSpawns.setLen(0)
      for creature in creatures.creatures:
        test.creatureSpawns.add(creature.obj.getWorldPosition())
    gs.shake = 0.0
    music.updateMusic()
    showLevelIntro()

proc startRun() =
  ## Begins the run with the joined players (P1 always in).
  gs.playerCount = max(1, gs.joined.count(true))
  resetRun()
  menu.hideMenu()
  creatures.clearCreatures()
  let startLevel = clamp(requestedLevel(), 0, max(0, gs.levelCount - 1))
  gs.levelIndex = startLevel
  if not world.loadWorld(startLevel):
    return
  creatures.spawnPending()
  amoeba.resetAmoeba()
  net.hostLevelChanged()
  music.updateMusic()
  showLevelIntro()

proc completeLevel() =
  let bonus = int(gs.timeLeft) * gs.timeBonusPerSecond
  addScore(bonus)
  let hero = world.playerObj()
  if hero != nil:
    world.playSound(hero, "WinSound")
  ui.showMessage("CAVE CLEARED!", CompleteTime)
  ui.showSubMessage(&"TIME BONUS +{bonus}", CompleteTime)
  enterPhase(phComplete)

proc updateCamera(deltaTime: float32) =
  if mainCamera == nil:
    return
  # Bounding box of all active heroes (down players don't count).
  var
    minX, maxX, minY, maxY: float32
    count = 0
  for hero in world.players:
    if hero.obj == nil or hero.down:
      continue
    let position = hero.obj.getWorldPosition()
    if count == 0:
      minX = position.fX
      maxX = position.fX
      minY = position.fY
      maxY = position.fY
    else:
      minX = min(minX, position.fX)
      maxX = max(maxX, position.fX)
      minY = min(minY, position.fY)
      maxY = max(maxY, position.fY)
    inc count
  if count == 0:
    return

  # Frustum zoom: zoom out (never in) so every hero fits with margin, but
  # never past the cave bounds - showing the void around the level (black
  # bands) looks broken. On caves no wider than the base frustum (cave 1)
  # this means no zoom at all.
  let
    baseW = cameraHalfW * 2.0
    baseH = cameraHalfH * 2.0
    needW = maxX - minX + CameraMargin * 2.0
    needH = maxY - minY + CameraMargin * 2.0
    maxW = max(baseW, min(baseW * CameraMaxZoom, worldMaxX * 2.0))
    maxH = max(baseH, min(baseH * CameraMaxZoom, worldMaxY * 2.0))
    targetW = clamp(max(baseW, needW), baseW, maxW)
    targetH = clamp(max(baseH, needH), baseH, maxH)
    alpha = 1.0'f32 - exp(-CameraLerpRate * deltaTime)
    zoomAlpha = 1.0'f32 - exp(-CameraZoomLerpRate * deltaTime)
  cameraHalfW += (targetW * 0.5 - cameraHalfW) * zoomAlpha
  cameraHalfH += (targetH * 0.5 - cameraHalfH) * zoomAlpha
  discard setFrustum(mainCamera, cameraHalfW * 2.0, cameraHalfH * 2.0,
                     cameraNear, cameraFar)

  let
    targetX = clamp((minX + maxX) * 0.5, -max(0.0'f32, worldMaxX - cameraHalfW),
                    max(0.0'f32, worldMaxX - cameraHalfW))
    targetY = clamp((minY + maxY) * 0.5, -max(0.0'f32, worldMaxY - cameraHalfH),
                    max(0.0'f32, worldMaxY - cameraHalfH))
  var cameraPosition: orxVECTOR
  discard getPosition(mainCamera, addr cameraPosition)
  cameraPosition.fX += (targetX - cameraPosition.fX) * alpha
  cameraPosition.fY += (targetY - cameraPosition.fY) * alpha

  if gs.shake > 0.0:
    gs.shake = max(0.0'f32, gs.shake - deltaTime * 22.0'f32)
    let
      shakeX = gs.shake * (getRandomU32(0, 1000).float32 / 500.0'f32 - 1.0)
      shakeY = gs.shake * (getRandomU32(0, 1000).float32 / 500.0'f32 - 1.0)
    cameraPosition.fX += shakeX
    cameraPosition.fY += shakeY

  discard setPosition(mainCamera, addr cameraPosition)

const
  ## dt multiplier used only for the scripted test, to compensate for the
  ## clock clamp (~1/240s) making sim time much slower than wall time.
  TestClockMultiplier = (if defined(testSlow): 1.0 else: 3.0).float32

proc runTestScript(deltaTime: float32) =
  ## Executes the scripted scenario: an ordered action table whose steps
  ## fire when test.time reaches their timestamps.
  when defined(debugHeartbeat):
    let previousSecond = int(test.time)
    test.time += deltaTime
    if int(test.time) > previousSecond and test.time < 12.0 and
        world.playerObj() != nil:
      let hero = world.playerObj()
      let playerPosition = hero.getWorldPosition()
      let playerSpeed = hero.getSpeed()
      let (inputX, inputY) = movement.inputDirection(world.players[0])
      echo "TEST t=", test.time.int, " phase=", gs.phase,
           " pos=(", playerPosition.fX, ",", playerPosition.fY, ") v=(",
           playerSpeed.fX, ",", playerSpeed.fY, ") in=(",
           inputX, ",", inputY, ") dirts=", world.dirts.len
  else:
    test.time += deltaTime

  if scenarioIndex == 0:
    ## Triple sim speed while verifying; restored on completion.
    setEnginePaused(false)
    discard setModifier(coreClock, CLOCK_MODIFIER_MULTIPLY,
                        TestClockMultiplier)

  when defined(testNoScript):
    return

  ## Due actions
  while scenarioIndex < testScenario.len and
      test.time >= testScenario[scenarioIndex].at:
    let action = testScenario[scenarioIndex]
    inc scenarioIndex
    case action.kind
    of taMove:
      movement.movementOverride[action.player] = some((action.dx, action.dy))
      test.moveUntil[action.player] = test.time + action.duration
    of taSpawnBoulder:
      let config =
        if action.config.len == 0 or action.config == "pair" or
            action.config == "floor": "Boulder"
        else: action.config
      let spawned = world.spawnBoulderAt(action.cx, action.cy, config)
      # Only the config-name-addressed spawn is the measured drop; extra
      # rocks ("pair", "floor") are scenario helpers and must not repoint
      # test.boulder at themselves.
      if action.config == "" or action.config == "Boulder":
        test.boulder = spawned
        if test.boulder != nil:
          test.boulderSpawnY = test.boulder.getWorldPosition().fY
    of taBoulderFell:
      ## Captured while the boulder is still alive: reading the object
      ## after a level reload would dereference a stale pointer.
      if test.boulder != nil:
        test.boulderFellBy =
          test.boulder.getWorldPosition().fY - test.boulderSpawnY
    of taSpawnGem:
      ## Drops a diamond right in front of the player, inside the corridor
      ## that has already been dug (spawning inside solid sand would eject
      ## the gem violently).
      let gem = objectCreateFromConfig("Diamond")
      if gem != nil and action.player < world.players.len:
        let playerPosition = world.players[action.player].obj.getWorldPosition()
        let (px, py) = world.cellOf(playerPosition)
        let position = world.cellWorld(px + 1, py)
        discard gem.setPosition(
          newVector(position.fX, position.fY, world.GemZ))
        discard gem.addFX("SparkleFX")
        world.gems.add(gem)
        when defined(debugContacts):
          echo "SPAWNED test gem at ", position.fX, ",", position.fY,
               " player at ", playerPosition.fX, ",", playerPosition.fY
    of taSpawnCreature:
      # cx < 0 means "on the current player cell" (used to test a blast
      # that catches the hero, which a fixed cell cannot guarantee).
      var cx = action.cx
      var cy = action.cy
      if cx < 0 and world.players.len > 0 and world.players[0].obj != nil:
        let (px, py) = world.cellOf(world.players[0].obj.getWorldPosition())
        cx = px
        cy = py
      test.spawnedCreature = creatures.spawnCreature(
        action.config, cx, cy,
        (if action.config == "Firefly": ckFirefly else: ckButterfly))
      testCheck(test.spawnedCreature != nil, "could not spawn " & action.config)
    of taCheckPatrol:
      if creatures.creatures.len == 1:
        let c = creatures.creatures[0]
        testCheck(c.cellX >= 15, "butterfly failed to cross the open gallery")
        # Open the roof before the next steering update, like a dig contact.
        testCheck(not creatures.isDazed(c.obj), "unexpected daze in open flight")
        world.clearCell(c.cellX, c.cellY - 1)
        testCheck(creatures.isDazed(c.obj), "no reaction time on breakthrough")
        creatures.clearCreatures()
        testCheck(world.isDestroyed(c.obj), "old creature body survived teardown")
      else:
        testCheck(false, "missing patrol butterfly")
      testCheck(creatures.spawnCreature("Butterfly", 1, 4, ckButterfly) == nil,
        "butterfly spawned in solid dirt")
    of taExplodeCreature:
      ## Regression: exploding a creature must leave no dangling record
      ## (a falling boulder once crashed updateCreatures this way). A
      ## butterfly bursts into diamonds, a firefly leaves nothing; the
      ## diamonds are queued for next frame (world.blastArea), so count
      ## the queue now and the real gems shortly afterwards
      ## (taCheckBlastGems).
      let firefly = test.spawnedCreature != nil and
                    objectKind(test.spawnedCreature) == "Firefly"
      if not firefly:
        test.gemsBeforeBlast = world.gems.len
      let before = world.pendingSpawnCount()
      let trackedBefore = creatures.creatures.len
      creatures.explodeCreature(test.spawnedCreature)
      let queued = world.pendingSpawnCount() - before
      if firefly:
        test.fireflyGemCount = queued
      elif not test.blastMeasured:
        # The amoeba-crystallisation butterfly later in the scenario must
        # not overwrite the metric the blast check already measured.
        test.explodedGemCount = queued
      testCheck(creatures.creatures.len == trackedBefore - 1,
        "creature record still tracked after explosion")
    of taCheckBlock:
      ## Assert the structural block kind of a cell (bricks blasts wreck,
      ## steel they do not).
      let expected = parseEnum[CellBlockKind](action.config)
      let actual = world.blockKindAt(action.cx, action.cy)
      testCheck(actual == expected,
        fmt"cell ({action.cx},{action.cy}) is {actual}, expected {expected}")
    of taCheckAmoeba:
      ## The amoeba must be alive and growing: the level places a blob
      ## and by now it has taken at least one more cell.
      var cells = 0
      for y in 0 ..< world.worldH:
        for x in 0 ..< world.worldW:
          if world.blockKindAt(x, y) == cbAmoeba:
            inc cells
      test.amoebaCells = cells
      testCheck(cells > 0, "no amoeba cells left in the cave")
      testCheck(objectCreateFromConfig("Amoeba") != nil,
        "the amoeba object is missing")
      testCheck(amoeba.lastOutcome == asAlive,
        fmt"amoeba is not alive ({amoeba.lastOutcome})")
    of taCheckGrowFx:
      ## A grown slime cell must have played the Grow animation (the blob
      ## sweeping in from the parent cell) - ORX only CREATES animations
      ## reachable from StartAnimList, so a Grow missing from that list made
      ## setCurrentAnim("Grow") fail and the cell just popped in.
      let growFx = world.lastGrowOverlay()
      testCheck(growFx.obj != nil,
        "no amoeba growth animation was started while the colony grew")
      # The animation must be switchable to at all, and the strip must be
      # rotated to face the parent cell (0 = grew from the left).
      let probe = objectCreateFromConfig("Amoeba")
      if probe == nil:
        testCheck(false, "could not create an Amoeba object")
      else:
        let switched = probe.setCurrentAnim("Grow".cstring)
        testCheck(switched.isSuccess and $probe.getCurrentAnim() == "Grow",
          "the Amoeba animation set has no usable Grow animation " &
          "(is Grow in StartAnimList?)")
        discard objectDelete(probe)
    of taCheckAmoebaDiamonds:
      ## A butterfly exploding next to the slime crystallises the amoeba
      ## cells the blast caught - they become diamonds, not empty space
      ## (the original: an explosion turns every non-steel cell of the 3x3
      ## into diamonds when a butterfly is what exploded). The rest of the
      ## colony keeps growing.
      var left = 0
      var diamonds = 0
      for y in 0 ..< world.worldH:
        for x in 0 ..< world.worldW:
          if world.blockKindAt(x, y) == cbAmoeba:
            inc left
      for gem in world.gems:
        if not world.isDestroyed(gem):
          let (gx, gy) = world.cellOf(gem.getWorldPosition())
          if gx >= 9 and gx <= 11 and gy >= 15 and gy <= 17:
            inc diamonds
      test.amoebaLeft = left
      test.amoebaDiamonds = diamonds
      testCheck(diamonds >= 3,
        fmt"butterfly blast on amoeba produced only {diamonds} diamonds " &
        "(expected 3+ in the blast)")
    of taCheckFireflyHurts:
      ## The firefly blast must kill a hero standing in it (lives drop).
      ## The hero is invulnerable right after a respawn, so force the
      ## timers clear first.
      var hit = false
      for hero in world.players:
        if hero.obj != nil and hero.lives < gs.livesStart:
          hit = true
      test.fireflyHurtHero = hit
      testCheck(hit, "a firefly blast did not hurt the hero standing in it")
      # Put the hero back so the rest of the scenario (exit teleport) can
      # run: the blast killed it and started a respawn delay.
      if hit and world.players.len > 0:
        var hero = addr world.players[0]
        hero.lives = gs.livesStart
        hero.respawnTimer = 0.0
        hero.invulnTimer = 0.0
        discard hero.obj.enable(true)
    of taCheckThud:
      # Both the rock-on-rock landing and the single boulder dropping to
      # the cave floor must have thudded. The threshold used to be 330,
      # above the ~255 units/s of a one-cell drop, so short falls were
      # silent; the counters make that regression impossible.
      testCheck(gs.rockRockThudCount > 0,
        "boulder-on-boulder landing made no thud sound")
      testCheck(gs.thudCount > gs.rockRockThudCount,
        "a boulder landing on the cave floor made no thud sound")
    of taCheckBlastGems:
      ## The diamonds are one frame old now (queued spawns flushed at
      ## end of the detonation frame): they must really exist.
      test.blastGemsSeen = world.gems.len - test.gemsBeforeBlast
      test.blastMeasured = true
      for gem in world.gems:
        if not world.isDestroyed(gem):
          # The gems have had a frame to settle, so match by cell rather
          # than by exact spawn position.
          let (gx, gy) = world.cellOf(gem.getWorldPosition())
          if gx == action.cx and gy == action.cy:
            test.butterflyCellHasGem = true
    of taFakeQuota:
      ## Capture the collected-gem count before the level resets: the
      ## final checks run after cave 2 has loaded.
      test.collectedBeforeExit = gs.collected
      gs.collected = gs.needed
    of taTeleport:
      test.exitTeleported = true
      if action.player < world.players.len:
        discard world.players[action.player].obj.setWorldPosition(
          world.cellWorld(action.cx, action.cy))
    of taKillPlayer:
      discard world.killPlayer(action.player, "Test crush")
    of taCheckRespawn:
      if action.player < world.players.len:
        let hero = world.players[action.player]
        if hero.obj != nil:
          let position = hero.obj.getWorldPosition()
          let spawnPosition = world.cellWorld(hero.spawnX, hero.spawnY)
          test.respawned[action.player] =
            hypot(position.fX - spawnPosition.fX,
                  position.fY - spawnPosition.fY) < 10.0
    of taGiveBomb:
      ## Test: put a bomb in the player's pocket (the pickup path is
      ## covered by the bomb contact itself; this keeps the timing tight).
      ## The fuse is shortened so the 2.5 s default cannot outlive the
      ## cave: the scenario reaches the exit ~2 s after planting.
      gs.bombs[action.player] = 1
      gs.bombFuse = 0.3'f32
      test.bombState.add("given")
    of taPlantBomb:
      if world.plantBomb(action.player):
        test.bombState.add("planted")
        if world.plantedBombs.len > 0:
          test.bombX = world.plantedBombs[^1].x
          test.bombY = world.plantedBombs[^1].y
      else:
        test.bombState.add("plant-failed")
    of taCheckFacing:
      ## The hero must face the direction it moves: walking left flips the
      ## sprite (setFlip true), walking right un-flips it. The sprite art is
      ## a 3/4 view so the flip is visible; this asserts the engine side.
      if world.players.len > 0 and world.players[0].obj != nil:
        var fx, fy: orxBOOL
        discard world.players[0].obj.getFlip(addr fx, addr fy)
        if action.dx < 0.0'f32:
          test.facingLeftOk = fx
          testCheck(fx, "hero walking left is not mirrored (facing flip)")
        else:
          test.facingRightOk = not fx
          testCheck(not fx, "hero walking right is still mirrored")
    of taCheckBomb:
      ## After the fuse the bomb must have gone off: destroyed, a hole in
      ## the terrain around it (blasted brick), and no leftover bomb.
      testCheck(test.bombState.len >= 2 and test.bombState[1] == "planted",
        "the bomb was not planted (" & $test.bombState & ")")
      testCheck(world.plantedBombs.len == 0,
        "the planted bomb never detonated")
      # The blast is 5x5: the cell the bomb sat in is empty now (it was
      # either dirt or open ground; the blast clears whatever was there).
      testCheck(test.bombX > 0 and
        world.blockKindAt(test.bombX, test.bombY) == cbNone,
        "the bomb blast did not clear the cell it was planted in (" &
        $test.bombX & "," & $test.bombY & " kind=" &
        $world.blockKindAt(test.bombX, test.bombY) & ")")
    of taCaptureCoop:
      ## Record the co-op boulder's x. Called three times: at the start,
      ## after ONE hero pushed for a while (must be unchanged), and after
      ## TWO pushed together (must have moved).
      for boulder in world.boulders:
        if not world.isDestroyed(boulder) and
            objectKind(boulder) == "BoulderCoop":
          test.coopX.add(boulder.getWorldPosition().fX)
          break
    of taCaptureCoopApproach:
      ## Record where the hero got to while walking towards the co-op
      ## boulder from a few cells away. Regression for the "cannot move
      ## towards it at all" bug: the push block used the 140-unit
      ## heave-reach instead of the 56-unit touching reach, so the hero was
      ## frozen four cells before the rock.
      if action.player < world.players.len and
          world.players[action.player].obj != nil:
        test.coopApproachX =
          world.players[action.player].obj.getWorldPosition().fX
    of taCheckCoop:
      testCheck(test.coopX.len >= 3,
        "co-op boulder samples missing (" & $test.coopX.len & ")")
      if test.coopX.len >= 3:
        let one = test.coopX[1] - test.coopX[0]
        let two = test.coopX[2] - test.coopX[1]
        testCheck(abs(one) < 6.0'f32,
          "one hero moved the co-op boulder (" & $one & " units)")
        testCheck(two > 20.0'f32,
          "two heroes did not shove the co-op boulder (" & $two & " units)")
      # Walking up to the rock: the hero starts at cell 21 (x ~ 48) and
      # must close most of the distance to the boulder (its edge is ~120),
      # i.e. it must not be stopped several cells short of it.
      testCheck(test.coopApproachX > 95.0'f32,
        "a hero walking up to the co-op boulder was stopped " &
        $test.coopApproachX & " units from the left edge (invisible wall)")
    of taCaptureCollected:
      test.collectedMid = gs.collected
    of taScreenshot:
      discard screenshots.takeScreenshot()
    of taFinish:
      if test.mp:
        runFinalChecksMp()
      else:
        runFinalChecks()
      setEnginePaused(false)
      discard eventSendShort(EVENT_TYPE_SYSTEM, SYSTEM_EVENT_CLOSE.orxU32)

  ## Movement override lifetime
  for playerIndex in 0 ..< 4:
    if movement.movementOverride[playerIndex].isSome and
        test.time >= test.moveUntil[playerIndex] and
        not test.completed:
      movement.movementOverride[playerIndex] =
        options.none((float32, float32))

  ## Completion detection while walking into the exit
  if test.exitTeleported and not test.completed and
      (gs.levelCompleted or gs.phase == phComplete):
    test.completed = true
    movement.movementOverride[0] = options.none((float32, float32))

  ## Track cave-2 creature travel so the test can assert they keep moving
  ## (wall-hugging steering must never stall them).
  if test.creatureSpawns.len > 0:
    if test.creaturePath.len != creatures.creatures.len:
      test.creaturePath.setLen(creatures.creatures.len)
      test.creatureLastPos.setLen(creatures.creatures.len)
    for i, creature in creatures.creatures:
      if creature.obj == nil:
        continue
      let position = creature.obj.getWorldPosition()
      if test.creaturePath[i] == 0.0 and
          test.creatureLastPos[i].fX == 0.0 and
          test.creatureLastPos[i].fY == 0.0:
        discard
      else:
        test.creaturePath[i] += hypot(
          position.fX - test.creatureLastPos[i].fX,
          position.fY - test.creatureLastPos[i].fY)
      test.creatureLastPos[i] = position

var
  viewportFlashActive = false

proc updateDeathFlash(deltaTime: float32) =
  ## Tints the viewport background red while `gs.deathFlash` counts down,
  ## then restores the cave background. ORX colors are 0..1 floats here
  ## (config 0..255 values get normalized by ORX's own parser).
  if gs.deathFlash > 0.0:
    gs.deathFlash = max(0.0'f32, gs.deathFlash - deltaTime)
    var
      flashRGB = newVector(0.75, 0.12, 0.12)
      flashColor: orxCOLOR
    discard setColor(addr flashColor, addr flashRGB, 1.0)
    discard setBackgroundColor(mainViewport, addr flashColor)
    viewportFlashActive = true
  elif viewportFlashActive:
    var
      caveRGB = newVector(0.035, 0.027, 0.047)
      caveColor: orxCOLOR
    discard setColor(addr caveColor, addr caveRGB, 1.0)
    discard setBackgroundColor(mainViewport, addr caveColor)
    viewportFlashActive = false

proc updateClientFrame(deltaTime: float32) =
  ## A networked client's per-frame work: consume queued host messages,
  ## advance the HUD timers and follow the camera. No physics, no
  ## contacts, no creatures - the host owns all of that.
  for text in net.session.pendingText:
    ui.showMessage(text, 1.6)
  net.session.pendingText.setLen(0)
  if gs.phase == phIntro:
    gs.phaseTimer -= deltaTime
    if gs.phaseTimer <= 0.0:
      enterPhase(phPlaying)
  elif gs.phase == phCountdown:
    # After the host's countdown the snapshot phase takes over.
    gs.phaseTimer -= deltaTime

proc sendClientInput(deltaTime: float32) =
  ## Sends this tick's input for the local hero to the host and applies it
  ## locally right away (client-side prediction).
  if world.players.len == 0 or net.session.slot >= world.players.len:
    return
  var direction = movement.inputDirection(world.players[net.session.slot])
  if net.netDiagWalk:
    direction = (1.0'f32, 0.0'f32)
  net.captureLocalInput(direction.x, direction.y, deltaTime)

proc updateGame(clockInfo: ptr orxCLOCK_INFO; context: pointer) {.cdecl.} =
  if isActive("Quit") or (net.netQuitTick != 0 and
      net.sessionAgeFrames() >= net.netQuitTick):
    # netQuitTick is a test hook (ROCKRUN_NET_QUIT=<tick>) that drives the
    # same shutdown path as pressing Esc, so the Bye-on-quit handshake is
    # scriptable.
    setEnginePaused(false)
    discard eventSendShort(EVENT_TYPE_SYSTEM, SYSTEM_EVENT_CLOSE.orxU32)
    return

  let deltaTime = clockInfo.fDT.float32

  # Network: drain ENet first so this tick's logic sees the newest
  # snapshots (client) or player inputs (host).
  if net.netActive():
    net.pollEvents(deltaTime)
  if net.session.error.len > 0 and not net.netActive():
    # The session just ended (rejected token, host left, timeout): tell
    # the player why instead of silently going quiet.
    echo "Net: ", net.session.error
    if not headlessBuild:
      ui.showMessage(net.session.error, 4.0)
      enterPhase(phModeSelect)
      menu.showMenu()
    net.session.error = ""

  # Pause and restart belong to the host: on a client they would act on a
  # cave it does not own (setEnginePaused would re-enable the simulation
  # the client disables on purpose, and reloadLevel would reload the cave
  # from the local level definition, undoing every dug cell the host never
  # diffed again).
  let clientKeyFire = net.netClientKeyTick != 0 and
    net.currentTick() == net.netClientKeyTick
  if not headlessBuild and (hasBeenActivated("Pause") or clientKeyFire) and
      gs.phase in {phPlaying, phPaused}:
    if net.isClient():
      ui.showSubMessage("Only the host can pause", 1.2)
    elif gs.phase == phPlaying:
      setEnginePaused(true)
      enterPhase(phPaused)
      ui.showMessage("PAUSED", 0.0)
      ui.showSubMessage("Space / Start to resume", 0.0)
    else:
      setEnginePaused(false)
      enterPhase(phPlaying)
      ui.hideMessages()

  if not headlessBuild and hasBeenActivated("ToggleFullScreen"):
    toggleFullscreen()

  # Plant a bomb: each player slot has its own key/button.
  if gs.phase == phPlaying and not headlessBuild:
    for slot in 0 ..< 4:
      let action = if slot == 0: "PlantBomb" else: "PlantBombP" & $(slot + 1)
      if hasBeenActivated(action):
        if world.plantBomb(slot):
          gs.hudDirty = true

  if not headlessBuild and hasBeenActivated("Restart"):
    if net.isClient():
      ui.showSubMessage("Only the host can restart the cave", 1.2)
    elif gs.phase in {phGameOver, phAllComplete}:
      startRun()
    elif gs.phase in {phPlaying, phPaused}:
      setEnginePaused(false)
      reloadLevel()

  if not headlessBuild and hasBeenActivated("TakeScreenshot"):
    discard screenshots.takeScreenshot()

  # Persist the actual pause semantics: the sim only runs when playing.
  if net.isClient() and not headlessBuild:
    # A networked client never simulates the shared world: it renders the
    # host's snapshots (applied in net.applyState) and sends its input.
    updateClientFrame(deltaTime)
    updateDeathFlash(deltaTime)
    gs.worldClockTime += deltaTime
    updateCamera(deltaTime)
    ui.updateUi(deltaTime)
    music.updateMusic()
    net.updatePrediction(deltaTime)
    sendClientInput(deltaTime)
    # Snapshot reconciliation destroys and creates objects just like the
    # host's game logic does, so the deferred delete/spawn queues must be
    # flushed here too - otherwise a dug cell or a collected gem keeps
    # drawing forever on the client.
    world.flushDestroyed()
    world.flushPendingSpawns()
    net.clientFlush()
    return

  # The crash probe and the amoeba hooks wait for the world to be ready:
  # they used to fire at one exact tick, and if the target hero had not
  # spawned yet (or was still invulnerable after a respawn) the chance was
  # gone and the test failed for the wrong reason.
  if net.netCrushTick != 0 and crushArmed and
      net.peerAgeTicks() >= net.netCrushTick:
    if net.hostCrushProbe():
      crushArmed = false

  if net.netAmoebaTick != 0 and amoebaArmed and
      net.peerAgeTicks() >= net.netAmoebaTick:
    amoebaArmed = false
    # Test hook: force the amoeba to "too big" so its conversion into
    # boulders goes through the network path.
    amoeba.forceTooBig()
    echo "NETDIAG amoeba forced too big at tick ", net.session.tick,
         " boulders=", world.boulders.len

  if net.netAmoebaGrowTick != 0 and amoebaGrowArmed and
      net.peerAgeTicks() >= net.netAmoebaGrowTick:
    amoebaGrowArmed = false
    # Grow the colony until it hits the "too big" limit, like a real run.
    amoeba.forceGrow(500)
    echo "NETDIAG amoeba grown at tick ", net.session.tick,
         " boulders=", world.boulders.len

  if net.isHost() and net.netSpinTest and world.boulders.len > 0:
    # TEST HOOK (ROCKRUN_NET_SPIN): spins boulders[0] - in cave 1 that is
    # the topmost boulder, row 4 col 17 - so rotation replication can be
    # verified. It looks like a bug in play (one boulder rotating in place
    # forever); it only happens when the env var is set.
    let b = world.boulders[0]
    if b != nil and not world.isDestroyed(b):
      if not spinHookLogged:
        spinHookLogged = true
        echo "NETDIAG hook: ROCKRUN_NET_SPIN is spinning the topmost boulder"
      discard b.setWorldRotation(b.getWorldRotation() + 0.05'f32)

  if net.isHost() and net.netDiagWalk:
    # Test hook: the host hero walks right (and digs) so the terrain-diff
    # path can be exercised without a human at the keyboard.
    movement.movementOverride[0] = some((1.0'f32, 0.0'f32))

  if gs.phase == phPlaying:
    world.updateBombs(deltaTime)

  if gs.phase != phPaused:
    contacts.processContacts()

  case gs.phase
  of phModeSelect:
    if menu.handleLobby(deltaTime):
      startRun()
  of phIntro:
    if net.isHost() and net.session.dedicated and gs.playerCount == 0:
      # Dedicated server waiting for its first player: the clock must not
      # run and no countdown should start on an empty cave.
      gs.phaseTimer = IntroTime
    else:
      gs.phaseTimer -= deltaTime
      if gs.phaseTimer <= 0.0:
        if test.active or net.session.dedicated:
          # Scripted tests and the dedicated server go straight into play.
          enterPhase(phPlaying)
        else:
          startCountdown()
  of phCountdown:
    gs.phaseTimer -= deltaTime
    if gs.phaseTimer <= 0.0:
      if countdownStep > 1:
        dec countdownStep
        gs.phaseTimer = CountdownBeat
        # +0.1 keeps the number visible until the next beat replaces it.
        ui.showMessage($countdownStep, CountdownBeat + 0.1)
        world.playSound(audioObject, "BeepSound")
      else:
        ui.showMessage("GO!", 0.8)
        world.playSound(audioObject, "BeepGoSound")
        enterPhase(phPlaying)
  of phPlaying:
    gs.timeLeft = max(0.0'f32, gs.timeLeft - deltaTime)
    if gs.timeLeft <= 0.0 and not gs.timeExpired:
      # The clock ran out: every alive hero dies once; respawns then
      # continue in the mined cave.
      gs.timeExpired = true
      for hero in world.players:
        discard world.killPlayer(hero.index, "Out of time")
      gs.deathFlash = DeathFlashTime
      ui.showMessage("OUT OF TIME", 1.6)
    for hero in world.players.mitems:
      movement.updatePlayer(hero, deltaTime)
      if hero.respawnTimer > 0.0:
        hero.respawnTimer = max(0.0'f32, hero.respawnTimer - deltaTime)
        # Dead blink: flashing the corpse on and off at ~10Hz makes the
        # death readable at a glance.
        let blinkOn = int(hero.respawnTimer * 20.0) mod 2 == 0
        if not headlessBuild:
          discard hero.obj.enable(blinkOn)
        if hero.respawnTimer <= 0.0:
          if not headlessBuild:
            discard hero.obj.enable(true)
          world.respawnPlayer(hero.index)
      if hero.invulnTimer > 0.0:
        hero.invulnTimer = max(0.0'f32, hero.invulnTimer - deltaTime)
    if world.players.len > 0 and world.players.allIt(it.down):
      ui.showMessage("GAME OVER", 0.0)
      ui.showSubMessage(
        &"Final score: {gs.score} - press R / Y to retry", 0.0)
      enterPhase(phGameOver)
    creatures.crushCreaturesByBoulders()
    creatures.updateCreatures(deltaTime)
    amoeba.updateAmoeba(deltaTime)
    if not gs.exitOpen and gs.collected >= gs.needed:
      world.openExit()
      ui.showSubMessage("EXIT OPEN!", 2.0)
  of phComplete:
    gs.phaseTimer -= deltaTime
    if gs.phaseTimer <= 0.0:
      if gs.levelIndex + 1 >= gs.levelCount:
        ui.showMessage("ALL CAVES CLEARED!", 0.0)
        ui.showSubMessage(
          &"Final score: {gs.score} - press R / Y to play again", 0.0)
        enterPhase(phAllComplete)
      else:
        inc gs.levelIndex
        reloadLevel()
  else:
    discard

  if gs.phase == phPlaying and gs.levelCompleted:
    completeLevel()

  if not headlessBuild:
    updateDeathFlash(deltaTime)
    updateCamera(deltaTime)
    ui.updateUi(deltaTime)
    music.updateMusic()
  gs.worldClockTime += deltaTime
  when defined(debugHeartbeat):
    inc startupFrames
    if startupFrames mod 120 == 0:
      echo "HEARTBEAT frame=", startupFrames, " time=", gs.worldClockTime,
           " phase=", gs.phase

  if test.active:
    runTestScript(deltaTime)

  if net.hostRoundResetRequested:
    # Dedicated server: the last player left, so the next party starts on
    # a fresh cave with a new token.
    net.hostRoundResetRequested = false
    gs.playerCount = 0
    gs.joined = [false, false, false, false]
    creatures.clearCreatures()
    if world.loadWorld(gs.levelIndex):
      creatures.spawnPending()
      amoeba.resetAmoeba()
    net.roomToken = net.generateRoomToken()
    net.roomTokenSet = true
    net.hostLevelChanged()
    echo "Net: party over; waiting with token ", net.roomToken
    enterPhase(phIntro)
    gs.phaseTimer = 0.0

  if net.isHost():
    inc net.session.tick
    net.broadcastState(net.buildState(net.session.tick))
    net.hostFlush()

  ## Speed snapshot for impact sounds: physics runs after this callback in
  ## the same clock tick, so this is the last chance to record pre-impact
  ## velocities (contacts are drained next frame, after the solver has
  ## already stopped the bodies).
  contacts.snapshotSpeeds()

  ## End of frame: release objects destroyed during it (see
  ## world.destroyObject for why deletion is deferred), then create the
  ## objects queued for next frame (explosion/amoeba cell replacements) -
  ## never in the same frame their predecessors were removed.
  world.flushDestroyed()
  world.flushPendingSpawns()
  if perfEnabled:
    inc perfFrames
    let now = epochTime()
    if perfLast == 0.0:
      perfLast = now
      perfStart = now
    elif now - perfLast >= 2.0:
      let fps = perfFrames.float / (now - perfStart)
      echo "FPS ", fps.int, " bodies=", world.bodyCount(),
           " blocks=", world.blocks.len
      perfFrames = 0
      perfStart = now
      perfLast = now

proc checkInputBindings(): bool =
  ## Verifies both keyboard and controller bindings from config.
  type Expected = tuple[action: string; expectedType: orxINPUT_TYPE;
                        expectedId: orxENUM]
  const expectations = [
    (action: "Quit", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_ESCAPE).orxENUM),
    (action: "Quit", expectedType: INPUT_TYPE_JOYSTICK_BUTTON,
     expectedId: ord(JOYSTICK_BUTTON_BACK_1).orxENUM),
    (action: "Pause", expectedType: INPUT_TYPE_JOYSTICK_BUTTON,
     expectedId: ord(JOYSTICK_BUTTON_START_1).orxENUM),
    (action: "Restart", expectedType: INPUT_TYPE_JOYSTICK_BUTTON,
     expectedId: ord(JOYSTICK_BUTTON_Y_1).orxENUM),
    (action: "Confirm", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_ENTER).orxENUM),
    (action: "Confirm", expectedType: INPUT_TYPE_JOYSTICK_BUTTON,
     expectedId: ord(JOYSTICK_BUTTON_A_1).orxENUM),
    (action: "MoveLeft", expectedType: INPUT_TYPE_JOYSTICK_BUTTON,
     expectedId: ord(JOYSTICK_BUTTON_LEFT_1).orxENUM),
    (action: "MoveXAxis", expectedType: INPUT_TYPE_JOYSTICK_AXIS,
     expectedId: ord(JOYSTICK_AXIS_LX_1).orxENUM),
    (action: "MoveYAxis", expectedType: INPUT_TYPE_JOYSTICK_AXIS,
     expectedId: ord(JOYSTICK_AXIS_LY_1).orxENUM),
    (action: "MoveLeftP2", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_LEFT).orxENUM),
    (action: "MoveLeftP2", expectedType: INPUT_TYPE_JOYSTICK_BUTTON,
     expectedId: ord(JOYSTICK_BUTTON_LEFT_2).orxENUM),
    (action: "MoveXAxisP2", expectedType: INPUT_TYPE_JOYSTICK_AXIS,
     expectedId: ord(JOYSTICK_AXIS_LX_2).orxENUM),
    (action: "JoinP2", expectedType: INPUT_TYPE_JOYSTICK_BUTTON,
     expectedId: ord(JOYSTICK_BUTTON_START_2).orxENUM),
    (action: "MoveLeftP3", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_J).orxENUM),
    (action: "MoveXAxisP3", expectedType: INPUT_TYPE_JOYSTICK_AXIS,
     expectedId: ord(JOYSTICK_AXIS_LX_3).orxENUM),
    (action: "JoinP3", expectedType: INPUT_TYPE_JOYSTICK_BUTTON,
     expectedId: ord(JOYSTICK_BUTTON_START_3).orxENUM),
    (action: "MoveLeftP4", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_NUMPAD_4).orxENUM),
    # Laptop-friendly P4 movement (TGFH, right-hand cluster) and picker
    # ([/]) so P4 works without a numpad.
    (action: "MoveLeftP4", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_F).orxENUM),
    (action: "MoveRightP4", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_H).orxENUM),
    (action: "MoveUpP4", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_T).orxENUM),
    (action: "MoveDownP4", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_G).orxENUM),
    (action: "PickPrevP4", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_NUMPAD_7).orxENUM),
    (action: "PickNextP4", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_NUMPAD_9).orxENUM),
    (action: "PickPrevP4", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_LBRACKET).orxENUM),
    (action: "PickNextP4", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_RBRACKET).orxENUM),
    (action: "ToggleFullScreen", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_F11).orxENUM),
    (action: "TakeScreenshot", expectedType: INPUT_TYPE_KEYBOARD_KEY,
     expectedId: ord(KEYBOARD_KEY_F12).orxENUM),
    (action: "MoveXAxisP4", expectedType: INPUT_TYPE_JOYSTICK_AXIS,
     expectedId: ord(JOYSTICK_AXIS_LX_4).orxENUM),
    (action: "JoinP4", expectedType: INPUT_TYPE_JOYSTICK_BUTTON,
     expectedId: ord(JOYSTICK_BUTTON_START_4).orxENUM)
  ]
  for expectation in expectations:
    var
      inputType: orxINPUT_TYPE
      inputId: orxENUM
      inputMode: orxINPUT_MODE
      found = false
    for slot in 0 ..< 4:
      if getBinding(expectation.action, slot.orxU32, addr inputType,
                    addr inputId, addr inputMode).isFailure:
        break
      if inputType == expectation.expectedType and
          inputId == expectation.expectedId:
        found = true
        break
    if not found:
      echo "Startup check failed: binding for ", expectation.action,
           " does not include ", expectation.expectedType, " #",
           expectation.expectedId.int
      return false
  result = true

proc checkNetProtocol(): bool =
  ## Round-trips every wire message type, so a protocol change that breaks
  ## encode/decode fails the normal startup test.
  var failures = 0
  template check(cond: untyped; what: string) =
    if not cond:
      echo "Startup check failed: net protocol ", what
      inc failures

  # Hello / Welcome (with the party token)
  var roomOut = ""
  check(decodeHello(encodeHello("4EKQ"), roomOut) and roomOut == "4EKQ",
        "hello with room token roundtrip")
  check(decodeHello(encodeHello(), roomOut) and roomOut == "",
        "hello without a token roundtrip")
  check(net.generateRoomToken().len == 4,
        "party token generator")
  var welcomeOut = NetWelcome(slot: 2, playerCount: 3, levelIndex: 4,
    levelCount: 5, lives: 3, diamondScore: 100, timeBonusPerSecond: 5,
    room: "4EKQ")
  var welcomeIn: NetWelcome
  check(decodeWelcome(encodeWelcome(welcomeOut), welcomeIn) and
        welcomeIn == welcomeOut, "welcome roundtrip")

  # LevelStart / Terrain / Event
  var levelIndex, playerCount: uint8
  check(decodeLevelStart(encodeLevelStart(3, 2), levelIndex, playerCount) and
        levelIndex == 3 and playerCount == 2, "levelStart roundtrip")
  # Terrain cells are 16-bit now: the low byte is the kind and the high
  # byte the fine-grain bitmask for refined sand.
  # Cells are 32-bit: kind in the low byte, grain mask below bit 16, and
  # TerrainGrainBit (0x10000) marking a refined cell. A 16-bit code could
  # not hold 16 mask bits plus a marker without a collision.
  let grid = @[0'u32, 1, 2, 3, 4, 0x10000'u32 or 0x0005'u32,
               TerrainGrainBit or 0xFFFF'u32, 3, 4, 0, 1, 2]
  var gridOut: seq[uint32]
  var gridW, gridH: int
  check(decodeTerrain(encodeTerrain(grid, 4, 3), gridOut, gridW, gridH) and
        gridOut == grid and gridW == 4 and gridH == 3, "terrain roundtrip")
  var eventText: string
  var eventDuration: float32
  check(decodeEvent(encodeEvent("EXIT OPEN!", 2.0), eventText, eventDuration) and
        eventText == "EXIT OPEN!" and abs(eventDuration - 2.0) < 0.001,
        "event roundtrip")

  # Terrain diff
  var changesOut = @[NetCellChange(index: 0'u16, code: 0'u32),
                     NetCellChange(index: 1299'u16, code: 3'u32),
                     NetCellChange(index: 5'u16,
                                   code: TerrainGrainBit or 0x0F0F'u32)]
  var changesIn: seq[NetCellChange]
  check(decodeTerrainDiff(encodeTerrainDiff(changesOut), changesIn) and
        changesIn == changesOut, "terrain diff roundtrip")
  check(not decodeTerrainDiff("\x09\x01", changesIn),
        "truncated terrain diff rejected")

  # Particle bursts: every registered FX config must have a wire code and
  # back (a new config without a code is silently dropped on the client).
  for config in ["DustPuff", "GemSparkle", "Explosion"]:
    var code: uint8
    var fxX, fxY: int16
    var fxCount: uint8
    check(decodeFx(encodeFx(fxCode(config), quantise(4.0), quantise(-8.0),
                            6'u8), code, fxX, fxY, fxCount) and
          code != 0'u8 and fxConfig(code) == config and
          fxCount == 6'u8,
          "fx roundtrip for " & config)

  # Input
  var seqNo: uint32
  var dx, dy: float32
  check(decodeInput(encodeInput(99, -1.0, 0.5), seqNo, dx, dy) and
        seqNo == 99 and abs(dx + 1.0) < 0.001 and abs(dy - 0.5) < 0.001,
        "input roundtrip")

  # State snapshot with every entity list populated
  var stateOut = NetState(tick: 1234, timeLeft: 42.5, score: 700, collected: 4,
    needed: 8, levelIndex: 2, phase: 3, flags: NetStateFlagExitOpen,
    exitPresent: true, exitX: quantise(64.0), exitY: quantise(-32.0))
  stateOut.heroes.add(NetHero(index: 0, character: 2, anim: 2,
    flags: NetHeroFlagInvuln, lives: 2, x: quantise(10.5),
    y: quantise(-20.25), vx: 235.0, vy: -235.0, invulnTimer: 1.5))
  stateOut.heroes.add(NetHero(index: 1, character: 0, anim: 1, lives: 3,
    x: quantise(-5.0), y: quantise(7.0)))
  stateOut.boulders.add(NetBoulder(id: 7, kind: 3, x: quantise(32.0),
    y: quantise(0.0), angle: quantiseAngle(1.25)))
  stateOut.gems.add(NetGem(id: 9, x: quantise(-1.5), y: quantise(2.5)))
  stateOut.creatures.add(NetCreature(id: 11, kind: 1, x: quantise(3.0),
    y: quantise(4.0)))
  var stateIn: NetState
  check(decodeState(encodeState(stateOut), stateIn) and
        stateIn.tick == stateOut.tick and stateIn.score == 700 and
        stateIn.collected == 4 and stateIn.needed == 8 and
        stateIn.heroes.len == 2 and stateIn.heroes[0].character == 2 and
        stateIn.heroes[0].anim == 2 and
        stateIn.heroes[0].lives == 2 and
        abs(dequantise(stateIn.heroes[0].x) - 10.5) < 0.125 and
        abs(dequantise(stateIn.heroes[0].y) + 20.25) < 0.125 and
        abs(stateIn.heroes[0].vx - 235.0) < 0.01 and
        stateIn.boulders.len == 1 and stateIn.boulders[0].kind == 3 and
        abs(dequantise(stateIn.boulders[0].y)) < 0.125 and
        abs(dequantiseAngle(stateIn.boulders[0].angle) - 1.25) < 0.001 and
        stateIn.gems.len == 1 and stateIn.gems[0].id == 9 and
        stateIn.creatures.len == 1 and stateIn.creatures[0].kind == 1 and
        stateIn.exitPresent and
        abs(dequantise(stateIn.exitX) - 64.0) < 0.125,
        "state roundtrip")

  # Entity counts must not lie: an amoeba colony that grows to the limit
  # turns into 200 boulders, which on the biggest caves pushes the world
  # past 255 boulders. The count used to be a uint8, so the snapshot
  # truncated and the reader desynchronised ("boulders, then garbage gems").
  var big = NetState(tick: 1, timeLeft: 100.0)
  for i in 0 ..< 400:
    big.boulders.add(NetBoulder(id: uint32(i + 1), kind: 1'u8,
      x: quantise(i.float32 * 4.0), y: quantise(0.0), angle: 0'u16))
  big.gems.add(NetGem(id: 9001, x: quantise(-1.0), y: quantise(-2.0)))
  var bigIn: NetState
  check(decodeState(encodeState(big), bigIn) and
        bigIn.boulders.len == 400 and bigIn.gems.len == 1 and
        bigIn.gems[0].id == 9001,
        "snapshot with >255 boulders (amoeba overshoot) roundtrip")
  # ... and a corrupted/truncated snapshot must be rejected, not silently
  # decoded into nonsense.
  let good = encodeState(big)
  check(not decodeState(good[0 ..< good.len - 5], bigIn),
        "truncated snapshot rejected")

  # A snapshot of the live world must encode and decode. (This check runs
  # before the first level is loaded, so the world may still be empty;
  # what matters is that the encoding is consistent with the model.)
  let live = encodeState(net.buildState(1))
  var liveIn: NetState
  check(live.withinLimit(net.NetMaxMessageSize) and
        decodeState(live, liveIn) and liveIn.tick == 1 and
        liveIn.heroes.len == world.players.len,
        "live world snapshot")

  # Garbage must never decode or crash.
  var junk: NetState
  check(not decodeState("", junk), "empty state rejected")
  check(not decodeState("\x07\x01", junk), "truncated state rejected")
  check(not decodeHello("\x01\x00"), "wrong version hello rejected")

  result = failures == 0

proc checkNetHandshake(): bool =
  ## Two ENet hosts in this process complete a real Hello/Welcome handshake.
  let probePort = 16789'u16
  let outcome = net.runNetSelfTest(probePort)
  if not outcome.ok:
    echo "Startup check failed: net handshake (", outcome.message, ")"
    return false
  result = true

proc runConfigChecks(): bool =
  if not checkInputBindings():
    return false
  if not checkNetProtocol():
    return false
  when not defined(testNoNetCheck):
    if not checkNetHandshake():
      return false

  for section in ["Player", "Player2", "Player3", "Player4",
                  "BoulderSmall", "Boulder", "BoulderBig", "BoulderHuge",
                  "BoulderCoop",
                  "Diamond", "Sand32", "SandFine", "Wall", "Steel", "Amoeba",
                  "Exit", "DustPuff", "GemSparkle", "Explosion",
                  "AudioSource",
                  "MenuSystem", "CreditsSystem"]:
    let testObject = objectCreateFromConfig(section)
    if testObject == nil:
      echo "Startup check failed: could not create object ", section
      return false
    if section notin ["DustPuff", "GemSparkle", "Explosion", "AudioSource",
                      "MenuSystem", "CreditsSystem"] and
        testObject.getWorkingGraphic() == nil:
      echo "Startup check failed: object ", section, " lacks a graphic"
      discard objectDelete(testObject)
      return false
    discard objectDelete(testObject)

  when not defined(testNoSoundCheck):
    # Sound configs are validated by file existence: creating and deleting
    # a sound in the same tick races miniaudio's async loader thread and
    # can crash the sound thread (observed in the audio job worker).
    for section in ["DigSound", "PushSound", "LandSound", "LandSound2",
                    "LandSound3", "HeavyLandSound", "ClinkSound",
                    "ExplodeSound", "GlassSound",
                    "CollectSound", "WinSound", "LoseSound",
                    "ExitOpenSound", "BeepSound", "BeepGoSound",
                    "MenuNavigate", "MenuSelect"]:
      if pushSection(section).isSuccess:
        let file = $getString("Sound")
        discard popSection()
        if not fileExists("data" / "sound" / file):
          echo "Startup check failed: missing sound file ", file,
               " for ", section
          return false
    for section in ["MenuMusic", "GameMusic", "GameMusic2", "GameMusic3",
                    "GameMusic4", "GameMusic5"]:
      if pushSection(section).isSuccess:
        let file = $getString("Music")
        discard popSection()
        if not fileExists("data" / "music" / file):
          echo "Startup check failed: missing music file ", file,
               " for ", section
          return false

  if not world.validateLevels():
    return false

  # Resolution independence: viewports cover the real window/screen while
  # both cameras keep their fixed 1280x720 logical layout. This catches a
  # viewport being pinned to a pixel size or a camera frustum drifting with
  # the display resolution.
  var sw, sh: orxFLOAT
  if getScreenSize(addr sw, addr sh).isFailure or sw <= 0 or sh <= 0:
    echo "Startup check failed: invalid screen size"
    return false
  for (vpName, vp) in [("main", mainViewport), ("hud", hudViewport)]:
    var vw, vh: orxFLOAT
    getSize(vp, addr vw, addr vh)
    if abs(vw.float32 - sw.float32) > 1.0 or
        abs(vh.float32 - sh.float32) > 1.0:
      echo "Startup check failed: ", vpName, " viewport ", vw, "x", vh,
           " does not fill the screen ", sw, "x", sh
      return false
  for (camName, cam) in [("MainCamera", mainCamera),
                         ("HudCamera", getCamera(hudViewport))]:
    if cam == nil:
      echo "Startup check failed: missing ", camName
      return false
    var fr: orxAABOX
    discard getFrustum(cam, addr fr)
    let fw = (fr.vBR.fX - fr.vTL.fX).float32
    let fh = (fr.vBR.fY - fr.vTL.fY).float32
    if abs(fw - 1280.0'f32) > 0.01'f32 or
        abs(fh - 720.0'f32) > 0.01'f32:
      echo "Startup check failed: ", camName, " frustum ", fw, "x", fh,
           " is not the 1280x720 logical layout"
      return false

  # Visual world sizes must not change with texture density: object size
  # (texture/frame pixels) times scale must keep the 720p world footprint.
  for (section, expected) in [
      ("Wall", 32.0), ("Steel", 32.0), ("Sand32", 32.0),
      ("SandFine", 8.0), ("Amoeba", 32.0), ("Exit", 32.0),
      ("Boulder", 32.0), ("BoulderSmall", 23.04),
      ("BoulderBig", 43.52), ("BoulderHuge", 53.76),
      ("BoulderCoop", 58.88),
      # The amoeba growth overlay must be one cell too: it used to be a
      # 64px strip at Scale 0.125 = 8x8 px, i.e. invisible.
      ("Diamond", 28.8)]:
    let testObject = objectCreateFromConfig(section)
    if testObject == nil:
      echo "Startup check failed: could not create object ", section
      return false
    let size = testObject.getSize()
    let scale = testObject.getScale()
    let worldSize = (size.fX * scale.fX).float32
    discard objectDelete(testObject)
    if abs(worldSize - expected.float32) > 0.05'f32:
      echo "Startup check failed: ", section, " draws at ", worldSize,
           " world units instead of ", expected,
           " (texture scale mismatch)"
      return false

  # Start screen/credits visibility and music: each screenshot should
  # show the start screen in the lobby and the credited tracks must map
  # to the caves. (The menu objects are created in init() after this
  # check, so only the config sections are verified here.)
  # Credits requirement: every used Kevin MacLeod track must have a
  # CreditsMusicLine text mentioning its title, and the license line must
  # name CC-BY 4.0 (incompetech FAQ).
  if pushSection("CreditsSystem").isSuccess:
    discard popSection()
  if not hasSection("CreditsLicense") or not hasSection("CreditsTitle"):
    echo "Startup check failed: credits screen sections missing"
    return false
  if pushSection("CreditsLicense").isSuccess:
    let line = $getString("String")
    discard popSection()
    if "Creative Commons" notin line or "Attribution 4.0" notin line:
      echo "Startup check failed: credits license line incomplete: ", line
      return false
  for (musicSection, title) in [
      ("MenuMusic", "Bit Quest"), ("GameMusic", "8bit Dungeon Level"),
      ("GameMusic2", "8bit Dungeon Boss"),
      ("GameMusic3", "Video Dungeon Crawl"), ("GameMusic4", "Bit Shift"),
      ("GameMusic5", "Pixelland")]:
    if pushSection(musicSection).isSuccess:
      let file = $getString("Music")
      discard popSection()
      if not fileExists("data" / "music" / file):
        echo "Startup check failed: missing music file ", file,
             " for ", musicSection
        return false
    # The matching credit line must exist and name the track.
    var credited = false
    for i in 1 .. 6:
      let section = "CreditsMusicLine" & $i
      if pushSection(section).isSuccess:
        let text = $getString("String")
        discard popSection()
        if title in text and "Kevin MacLeod" in text:
          credited = true
    if not credited:
      echo "Startup check failed: music track ", title,
           " is not credited on the credits screen"
      return false
  echo "Rockrun config checks passed"
  # Creatures flap while flying and the amoeba must pulse: their animation
  # set must resolve to the looping animation (an empty name means the
  # AnimationSet was dropped from the object config and the sprite would
  # sit frozen).
  for (section, anim) in [("Firefly", "FlyF"), ("Butterfly", "FlyB"),
                          ("Amoeba", "Pulse")]:
    let critter = objectCreateFromConfig(section)
    if critter == nil:
      echo "Startup check failed: could not create object ", section
      return false
    let current = critter.getCurrentAnim()
    discard objectDelete(critter)
    if current == nil or $current != anim:
      echo "Startup check failed: ", section, " has flight animation '",
           (if current == nil: "" else: $current), "' instead of ", anim
      return false
  # Start screen / character roster: all four animation sets must resolve
  # so any controller slot can pick any miner.
  for (section, character) in [("PlayerAnimSet", 0), ("PlayerAnimSet2", 1),
                               ("PlayerAnimSet3", 2), ("PlayerAnimSet4", 3)]:
    if not hasSection(section):
      echo "Startup check failed: missing character animation set ", section
      return false
    if gs.character.len <= character:
      echo "Startup check failed: missing character slot ", character
      return false
  for section in ["MenuCard1", "MenuCard2", "MenuCard3", "MenuCard4",
                  "MenuPrompt", "CreditsTitle", "CreditsLicense"]:
    if not hasSection(section):
      echo "Startup check failed: start/credits section missing: ", section
      return false
  # Crush rule: a moving huge boulder touching the hero from the SIDE
  # must never kill (classic BD: only a boulder dropping on the hero
  # crushes). The weight rule used to fire for any closing approach, so
  # nudging the biggest boulder killed whoever touched it.
  block:
    let
      boulder = objectCreateFromConfig("BoulderHuge")
      hero = objectCreateFromConfig("Player")
    if boulder == nil or hero == nil:
      echo "Startup check failed: could not create crush-rule test objects"
      return false
    discard boulder.setPosition(newVector(32.0, 0.0, 0.0))
    discard hero.setPosition(newVector(0.0, 0.0, 0.0))
    var sideNormal = newVector(1.0, 0.0, 0.0)
    var downNormal = newVector(0.0, -1.0, 0.0)
    # Sideways: boulder drifting left (toward the hero) must not crush.
    discard boulder.setSpeed(newVector(-60.0, 0.0, 0.0))
    if contacts.heroCrushTest(boulder, hero, sideNormal):
      echo "Startup check failed: a huge boulder approached from the side " &
           "crushed the hero"
      return false
    # From above: the same slow closure DOES crush (weight rule).
    discard boulder.setPosition(newVector(0.0, -32.0, 0.0))
    discard boulder.setSpeed(newVector(0.0, 60.0, 0.0))
    if not contacts.heroCrushTest(boulder, hero, downNormal):
      echo "Startup check failed: a huge boulder dropping onto the hero " &
           "did not crush"
      return false
    discard objectDelete(boulder)
    discard objectDelete(hero)

  # Boulders that can be held on the hero's head are decided by mass
  # against HoldMass (game.nim). Assert the configured scales/density
  # actually land on the intended side of that threshold: every boulder
  # except the largest must be holdable.
  for section in ["BoulderSmall", "Boulder", "BoulderBig", "BoulderHuge",
                  "BoulderCoop"]:
    let boulder = objectCreateFromConfig(section)
    if boulder == nil:
      echo "Startup check failed: could not create object ", section
      return false
    let mass = boulder.getMass()
    discard objectDelete(boulder)
    let holdable = section notin ["BoulderHuge", "BoulderCoop"]
    if (mass <= HoldMass) != holdable:
      echo "Startup check failed: ", section, " mass ", mass,
           " does not match the hold rule (HoldMass=", HoldMass, ")"
      return false
    # The co-op boulder must be far heavier than a hero can shove alone:
    # the push rule needs two heroes, so its mass has to dwarf a player's
    # (0.11) by a wide margin.
    if section == "BoulderCoop" and mass < 10.0'f32:
      echo "Startup check failed: BoulderCoop mass ", mass,
           " is too light for a two-hero rule"
      return false
  result = true

proc init(): orxSTATUS {.cdecl.} =
  echo "Rockrun starting with ORX ", getVersionFullString()

  setupResolution()

  if pushSection("Game").isSuccess:
    gs.levelCount = getS32("LevelCount").int
    gs.livesStart = getS32("Lives").int
    gs.maxPlayers = getS32("MaxPlayers").int
    gs.diamondScore = getS32("DiamondScore").int
    gs.timeBonusPerSecond = getS32("TimeBonusPerSecond").int
    discard popSection()
  if gs.maxPlayers < 1 or gs.maxPlayers > 4:
    gs.maxPlayers = 4
  gs.playerCount = 1

  if not headlessBuild:
    mainViewport = viewportCreateFromConfig("MainViewport")
    if mainViewport == nil:
      echo "Could not create the main viewport"
      return STATUS_FAILURE
    # Second viewport for the HUD: its camera never sees the world (z range),
    # so it only ever renders the HUD text on top of the game view.
    hudViewport = viewportCreateFromConfig("HudViewport")
    if hudViewport == nil:
      echo "Could not create the HUD viewport"
      return STATUS_FAILURE
    mainCamera = getCamera(mainViewport)
    if mainCamera == nil:
      echo "Could not fetch the main camera"
      return STATUS_FAILURE
    if pushSection("MainCamera").isSuccess:
      cameraHalfW = getFloat("FrustumWidth") * 0.5'f32
      cameraHalfH = getFloat("FrustumHeight") * 0.5'f32
      cameraNear = getFloat("FrustumNear")
      cameraFar = getFloat("FrustumFar")
      discard popSection()
    if cameraHalfW == 0.0:
      cameraHalfW = 640.0
      cameraHalfH = 360.0
    if cameraFar <= cameraNear:
      cameraNear = 0.0
      cameraFar = 4.0

    if not ui.initUi():
      return STATUS_FAILURE
    when defined(debugHud):
      discard objectCreateFromConfig("DebugSquare")

    audioObject = objectCreateFromConfig("AudioSource")
    if audioObject == nil:
      echo "Could not create the audio source"
      return STATUS_FAILURE
    if not menu.initMenu():
      return STATUS_FAILURE

  resetRun()
  resetCharacters()
  if startupTest or startupTestMp:
    gs.playerCount = (if startupTestMp: 2 else: 1)
    testScenario = (if startupTestMp: ScenarioMp else: Scenario)
    test = TestScript(active: true, mp: startupTestMp)
    if not runConfigChecks():
      return STATUS_FAILURE
  let hostSpec = netHostSpec()
  let clientSpec = netClientSpec()
  let serverSpec = netServerSpec()
  let token = tokenSpec()
  if noSoundRequested():
    world.soundEnabled = false
    music.setMuted(true)
  # A dedicated server has no local player: load the cave with zero heroes
  # (they are created as clients join) and hold the clock until the first
  # one does, so a party starts on a fresh cave.
  if serverSpec.requested:
    gs.playerCount = 0
    gs.joined = [false, false, false, false]
  let initialLevel = clamp(requestedLevel(), 0, max(0, gs.levelCount - 1))
  gs.levelIndex = initialLevel
  if not world.loadWorld(initialLevel):
    echo "Could not load the first level"
    return STATUS_FAILURE
  creatures.spawnPending()
  amoeba.resetAmoeba()
  if token.len > 0:
    net.roomToken = token
    net.roomTokenSet = true
    net.clientRoom = token
  if serverSpec.requested:
    # Dedicated party server: no local player, no window, no audio. It just
    # runs the cave and serves snapshots to whoever joins with the token.
    if not headlessBuild:
      echo "Net: --server needs a headless build (nim c -d:headless build)"
      return STATUS_FAILURE
    if net.roomToken.len == 0:
      # A party token is generated for every server start (or taken from
      # --token); the first joiner is told what it is, and the server log
      # shows it too.
      net.roomToken = net.generateRoomToken()
      net.roomTokenSet = true
    if net.startHost(serverSpec.port, dedicated = true):
      echo "Net: dedicated server on port ", serverSpec.port,
           " token ", net.roomToken
      # Waiting for the first player: the cave is loaded but the clock must
      # not run (and no phase countdown) until somebody joins.
      enterPhase(phIntro)
      gs.phaseTimer = 0.0
    else:
      echo "Net: could not host: ", net.session.error
      return STATUS_FAILURE
  elif hostSpec.requested:
    if net.startHost(hostSpec.port):
      gs.playerCount = 1
      gs.joined[0] = true
      echo "Net: hosting on port ", hostSpec.port
      showLevelIntro()
    else:
      echo "Net: could not host: ", net.session.error
      enterPhase(phModeSelect)
      menu.showMenu()
    music.updateMusic()
  elif clientSpec.requested:
    if net.startClient(clientSpec.host, clientSpec.port):
      echo "Net: connecting to ", clientSpec.host, ":", clientSpec.port
      # A client renders the host's world: local physics must not fight
      # the snapshot placement.
      enableSimulation(false)
      enterPhase(phIntro)
    else:
      echo "Net: could not connect: ", net.session.error
      enterPhase(phModeSelect)
      menu.showMenu()
    music.updateMusic()
  elif startupTest or startupTestMp:
    showLevelIntro()
    music.updateMusic()
  else:
    enterPhase(phModeSelect)
    menu.showMenu()
    music.updateMusic()

  if registerContactHandler().isFailure:
    echo "Could not register the physics handler"
    return STATUS_FAILURE

  coreClock = clockGet(CLOCK_KZ_CORE)
  if coreClock == nil:
    return STATUS_FAILURE
  result = clockRegister(coreClock, updateGame, nil, MODULE_ID_MAIN,
                         CLOCK_PRIORITY_NORMAL)
  initializationSucceeded = result.isSuccess

proc run(): orxSTATUS {.cdecl.} =
  if startupTest or startupTestMp:
    inc startupFrames
    if startupFrames >= StartupTestFrameCount and not test.active:
      return STATUS_FAILURE
  result = STATUS_SUCCESS

proc exit() {.cdecl.} =
  # Tell the other side we are leaving before the clock/renderer go away,
  # otherwise a dropped client lingers as a ghost hero until ENet times it
  # out.
  if net.netActive():
    net.stop()
  if coreClock != nil:
    discard unregister(coreClock, updateGame, nil)
  discard unregisterContactHandler()
  if not headlessBuild:
    music.stopMusic()
    menu.cleanupMenu()
  echo "Rockrun stopped"

proc bootstrap(): orxSTATUS {.cdecl.} =
  ## Finds the data directory next to the executable, in the working
  ## directory, or in the source tree, and registers all storages.
  for basePath in [
    getAppDir() / "data",
    getCurrentDir() / "data",
    currentSourcePath().parentDir().parentDir() / "data"
  ]:
    if not fileExists(basePath / "config" / "rockrun.ini"):
      continue
    result = addStorage(CONFIG_KZ_RESOURCE_GROUP, basePath / "config", false)
    if result.isFailure:
      return
    discard addStorage(TEXTURE_KZ_RESOURCE_GROUP, basePath / "texture", false)
    # Typefaces are located through the "Font" resource group.
    discard addStorage("Font", basePath / "font", false)
    discard addStorage(SOUND_KZ_RESOURCE_GROUP, basePath / "sound", false)
    discard addStorage(SOUND_KZ_RESOURCE_GROUP, basePath / "music", false)
    return
  echo "Could not find Rockrun data directory"
  result = STATUS_FAILURE

const HelpText = """
Rockrun - a physics-driven Boulder Dash successor.

Usage: rockrun [options]

Display
  --resolution WIDTHxHEIGHT   start windowed at an explicit size
                              (e.g. 1920x1080); default is 1280x720
  --fullscreen                start fullscreen in the monitor's native mode

Networked multiplayer
  --host [PORT]               host a listen server and play slot 1
                              (port defaults to 7890)
  --connect HOST[:PORT]       join a host as the next free slot
                              (e.g. --connect 192.168.1.20:7890)

Game
  --level N                   start the run on cave N (1-based)
  --no-sound                  mute all sound effects and the music

Testing
  --startup-test              run the scripted single-player test and exit
  --startup-test-mp           run the scripted multiplayer test and exit
  --help, -h                  show this text and exit

Controls: WASD (P1), arrows (P2), IJKL (P3), TGFH or numpad (P4),
Space/Start pause, R/Y restart cave, Enter/A confirm, F12 screenshot,
F11 fullscreen, Esc quits. Controllers are mapped per player slot.
"""

proc wantsHelp(): bool =
  ## --help / -h: print the options and exit before ORX opens a window.
  for param in commandLineParams():
    if param == "--help" or param == "-h":
      return true

when isMainModule:
  if wantsHelp():
    echo HelpText
    quit(0)
  if setBootstrap(bootstrap).isFailure:
    quit("Could not register the bootstrap callback")
  execute(init, run, exit)
  if not initializationSucceeded or
      ((startupTest or startupTestMp) and test.failures.len > 0):
    quit(1)
  if startupTest and test.boulder == nil:
    quit(1)
