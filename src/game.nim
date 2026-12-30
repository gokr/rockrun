## Central game state for Rockrun: phases, score, lives, timers.
##
## The module deliberately knows nothing about ORX objects; world.nim owns
## scene objects and contacts.nim owns physics events.

const
  ## World units are screen pixels; one cell of level data is one block.
  CellSize* = 32'f32
  ## Player linear speed in units/second.
  PlayerSpeed* = 235'f32
  ## Impact speeds for environmental feedback. Measured in-engine: a
  ## one-cell free fall (32 units under Gravity 1400) lands at ~255
  ## units/s, so the old 330 threshold muted every short drop and
  ## boulders seemed to land silently. 190 still ignores gentle resting
  ## contacts while letting one-cell drops thud.
  ThudMinSpeed* = 190'f32
  ClinkMinSpeed* = 230'f32
  ## Approach momentum (body mass x closing speed) that crushes a hero
  ## or creature. Mass scales with the boulder's sphere radius, so a
  ## huge boulder crushes from a tiny drop while a pebble needs a real
  ## one.
  CrushMomentum* = 10.0'f32
  ## Boulders heavier than this crush even when they settle slowly onto
  ## the hero - lighter ones can be held/stood under (dug out and
  ## supported on the head). Only the largest boulder crushes on a
  ## gentle landing: with the current density 12 and scales
  ## 0.36/0.5/0.68/0.84 the measured masses are pebble 0.50, classic
  ## 0.97, big 1.79 (all holdable) and huge 2.72 (crushing). The startup
  ## config check asserts these against the config so the threshold can
  ## never quietly drift out of range again.
  HoldMass* = 2.2'f32
  ## Approaches faster than this are impacts, not settling: a holdable
  ## boulder dropped onto the hero from height still crushes
  ## (a settle from digging under it closes at ~100-150 px/s,
  ## a one-cell drop at ~300).
  HoldCrushSpeed* = 250.0'f32
  ## Phase durations in seconds.
  IntroTime* = 1.7'f32
  DyingTime* = 1.6'f32
  CompleteTime* = 2.2'f32
  ## Respawn invulnerability window in seconds.
  InvulnTime* = 2.5'f32
  ## Red viewport flash duration after a death.
  DeathFlashTime* = 0.25'f32
  ## Round-start countdown: one beep per beat, then the long final one.
  CountdownBeat* = 0.5'f32
  ## Camera smoothing rate for the exponentially damped follow.
  CameraLerpRate* = 7.0'f32
  ## Slower damping for frustum zoom changes (calmer than the follow).
  CameraZoomLerpRate* = 3.5'f32
  ## Padding around the hero group the camera keeps on screen (px).
  CameraMargin* = 240.0'f32
  ## Maximum camera zoom-out factor (1.0 = base frustum).
  CameraMaxZoom* = 2.5'f32
  ## Analog stick dead zone.
  Deadzone* = 0.28'f32
  ## Bomb defaults: a short fuse and a 5x5 blast - the same reach as a
  ## firefly, but the player decides when and where.
  BombFuseTime* = 2.5'f32
  BombRadius* = 2
  ## Sound rate limits in seconds.
  ThudInterval* = 0.10'f32
  ClinkInterval* = 0.07'f32
  PushInterval* = 0.35'f32
  ## The four playable miners, in character-slot order. The order matches
  ## the animation strips / Player..Player4 configs and the crew art
  ## (Finn = yellow/orange, Gus = red/blue, Ruby = turquoise/orange,
  ## Ottoe = silver robot).
  CharacterNames*: array[4, string] = ["FINN", "GUS", "RUBY", "OTTOE"]

type
  Phase* = enum
    phModeSelect
    phIntro
    phCountdown
    phPlaying
    phPaused
    phComplete
    phGameOver
    phAllComplete

  Game* = object
    phase*: Phase
    phaseTimer*: float32
    playerCount*: int
    maxPlayers*: int
    score*: int
    livesStart*: int
    levelIndex*: int
    levelCount*: int
    diamondScore*: int
    timeBonusPerSecond*: int
    levelName*: string
    timeLeft*: float32
    needed*: int
    collected*: int
    exitOpen*: bool
    dirtDug*: int
    timeExpired*: bool ## clock hit zero; alive heroes die once
    runLives*: array[4, int] ## per-hero lives across the whole run
    runDown*: array[4, bool] ## per-hero out-of-lives state
    joined*: array[4, bool] ## lobby join state (P1 is always joined)
    character*: array[4, int] ## chosen character index per player slot
    bombs*: array[4, int] ## bombs each player is carrying
    bombFuse*: float32 ## seconds from planted to boom
    bombRadius*: int ## blast radius in cells (2 = 5x5)
    thudCount*: int ## impacts that actually triggered LandSound (tests)
    rockRockThudCount*: int ## boulder-on-boulder thuds (tests)
    lastThud*: float32
    lastClink*: float32
    lastPush*: float32
    lastDig*: float32
    lastSink*: float32
    worldClockTime*: float32
    shake*: float32
    deathFlash*: float32 ## red viewport flash remaining after a death
    hudDirty*: bool
    levelCompleted*: bool ## set by a contact with an open exit

var gs*: Game

proc resetRun*() =
  ## Resets everything for a fresh run from the first level.
  gs.score = 0
  gs.levelIndex = 0
  gs.dirtDug = 0
  gs.shake = 0.0
  gs.levelCompleted = false
  gs.timeExpired = false
  gs.worldClockTime = 0.0
  for i in 0 ..< 4:
    gs.runLives[i] = gs.livesStart
    gs.runDown[i] = false
    gs.bombs[i] = 0

proc resetCharacters*() =
  ## Default roster: one distinct miner per player slot.
  for i in 0 ..< 4:
    gs.character[i] = i
    gs.joined[i] = i == 0

proc enterPhase*(phase: Phase) =
  ## Enters a phase and initializes its timer.
  gs.phase = phase
  case phase
  of phIntro: gs.phaseTimer = IntroTime
  of phCountdown: gs.phaseTimer = CountdownBeat * 3.0
  of phComplete: gs.phaseTimer = CompleteTime
  else: gs.phaseTimer = 0.0
  gs.hudDirty = true

proc addScore*(points: int) =
  gs.score += points
  gs.hudDirty = true

proc gemsLeft*(): int =
  ## Diamonds still required before the exit opens.
  max(0, gs.needed - gs.collected)
