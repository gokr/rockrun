## Rockrun network wire protocol: message encode/decode only.
##
## No ORX and no ENet here - this module is pure Nim so it can be unit
## tested on its own. Positions travel as int16 fixed point (1/8 world
## unit), which covers a cave of +-4096 units (the biggest cave is
## 56x30 cells = +-896) with sub-pixel precision.
##
## Messages are a single leading byte tag followed by little-endian
## fields. Channel use (see net.nim): reliable channel 0 for control
## (hello/welcome/level/terrain/events), unreliable channel 1 for the
## per-tick input and state streams.

import std/math

const
  NetProtocolVersion* = 5'u8
  ## World units per quantisation step (1/8 unit).
  NetPosScale* = 8.0'f32

type
  NetMsgKind* = enum
    nmNone = 0
    nmHello = 1 ## client -> host (reliable): protocol version
    nmInput = 2 ## client -> host (unreliable): one tick of player input
    nmWelcome = 3 ## host -> client (reliable): assigned slot + cave data
    nmLevelStart = 4 ## host -> client (reliable): run starts (level index)
    nmTerrain = 5 ## host -> client (reliable): full cell grid
    nmEvent = 6 ## host -> client (reliable): transient UI message
    nmState = 7 ## host -> client (unreliable): world snapshot
    nmBye = 8 ## either way (reliable): leaving
    nmTerrainDiff = 9 ## host -> client (reliable): changed cells only
    nmFx = 10 ## host -> client (unreliable): a particle burst

  NetHero* = object
    index*: uint8 ## player slot 0..3
    character*: uint8 ## miner 0..3
    anim*: uint8 ## 0 idle, 1 run, 2 dig
    flags*: uint8 ## bit0 down, bit1 invulnerable, bit2 respawning
    lives*: uint8
    bombs*: uint8 ## bombs in this player's pocket
    x*, y*: int16 ## quantised position
    respawnTimer*, invulnTimer*: float32
    vx*, vy*: float32
    inputSeq*: uint32 ## last input from this hero's client the host applied

  NetBoulder* = object
    id*: uint32
    kind*: uint8 ## 0 small, 1 classic, 2 big, 3 huge
    x*, y*: int16
    angle*: uint16 ## world rotation as a fraction of a full turn
    ## No velocity/spin: a client has no physics simulation (it places
    ## bodies from the snapshot), so those would be dead weight - and the
    ## snapshot has to stay small: an amoeba colony turning into boulders
    ## can push a cave to ~370 rocks.

  NetGem* = object
    id*: uint32
    x*, y*: int16

  NetBomb* = object
    id*: uint32
    x*, y*: int16
    ## 0 = a pickup lying in the cave, 1 = planted with a live fuse
    state*: uint8

  NetCreature* = object
    id*: uint32
    kind*: uint8 ## 0 firefly, 1 butterfly
    x*, y*: int16

  NetState* = object
    tick*: uint32
    timeLeft*: float32
    score*: uint32
    collected*: uint16
    needed*: uint16
    levelIndex*: uint8
    phase*: uint8
    flags*: uint8 ## bit0 exitOpen, bit1 levelCompleted, bit2 timeExpired
    heroes*: seq[NetHero]
    boulders*: seq[NetBoulder]
    gems*: seq[NetGem]
    bombs*: seq[NetBomb]
    creatures*: seq[NetCreature]
    exitPresent*: bool
    exitX*, exitY*: int16

const
  NetStateFlagExitOpen* = 0x01'u8
  NetStateFlagLevelCompleted* = 0x02'u8
  NetStateFlagTimeExpired* = 0x04'u8

  NetHeroFlagDown* = 0x01'u8
  NetHeroFlagInvuln* = 0x02'u8
  NetHeroFlagRespawning* = 0x04'u8
  NetHeroFlagLeft* = 0x08'u8 ## the hero is facing left

# ---------------------------------------------------------------------------
# Quantisation
# ---------------------------------------------------------------------------

proc quantise*(value: float32): int16 {.inline.} =
  ## World unit -> capped int16 fixed point.
  clamp(round(value * NetPosScale), low(int16).float32,
        high(int16).float32).int16

proc dequantise*(value: int16): float32 {.inline.} =
  ## Fixed point -> world unit.
  value.float32 / NetPosScale

proc quantiseAngle*(radians: float32): uint16 {.inline.} =
  ## World rotation (radians, any range) -> a fraction of a full turn.
  ## Wrapping keeps a boulder that has rolled several revolutions inside
  ## the 16-bit range with sub-degree precision.
  const FullTurn = 2.0'f32 * PI
  var turns = radians / FullTurn
  turns = turns - floor(turns)
  uint16(round(turns * 65536.0'f32)) and 0xFFFF'u16

proc dequantiseAngle*(value: uint16): float32 {.inline.} =
  ## Fraction of a turn -> radians.
  const FullTurn = 2.0'f32 * PI
  value.float32 / 65536.0'f32 * FullTurn

# ---------------------------------------------------------------------------
# Byte buffer writer / reader (little endian)
# ---------------------------------------------------------------------------

type
  NetWriter* = object
    data*: string

proc putU8*(w: var NetWriter; value: uint8) =
  w.data.add(char(value))

proc putI8*(w: var NetWriter; value: int8) =
  w.data.add(char(cast[uint8](value)))

proc putU16*(w: var NetWriter; value: uint16) =
  w.data.add(char(value and 0xFF))
  w.data.add(char((value shr 8) and 0xFF))

proc putI16*(w: var NetWriter; value: int16) =
  w.putU16(cast[uint16](value))

proc putU32*(w: var NetWriter; value: uint32) =
  for shift in [0, 8, 16, 24]:
    w.data.add(char((value shr shift) and 0xFF))

proc putF32*(w: var NetWriter; value: float32) =
  w.putU32(cast[uint32](value))

proc putStr*(w: var NetWriter; value: string) =
  w.putU16(uint16(value.len))
  w.data.add(value)

type
  NetReader* = object
    data*: string
    pos*: int

proc atEnd*(r: NetReader): bool {.inline.} =
  r.pos >= r.data.len

proc remaining*(r: NetReader): int {.inline.} =
  max(0, r.data.len - r.pos)

proc getU8*(r: var NetReader; ok: var bool): uint8 =
  if r.pos + 1 > r.data.len:
    ok = false
    return 0
  result = uint8(r.data[r.pos])
  inc r.pos

proc getI8*(r: var NetReader; ok: var bool): int8 =
  cast[int8](r.getU8(ok))

proc getU16*(r: var NetReader; ok: var bool): uint16 =
  if r.pos + 2 > r.data.len:
    ok = false
    return 0
  result = uint16(r.data[r.pos]) or (uint16(r.data[r.pos + 1]) shl 8)
  r.pos += 2

proc getI16*(r: var NetReader; ok: var bool): int16 =
  cast[int16](r.getU16(ok))

proc getU32*(r: var NetReader; ok: var bool): uint32 =
  if r.pos + 4 > r.data.len:
    ok = false
    return 0
  result = 0
  for i in 0 .. 3:
    result = result or (uint32(r.data[r.pos + i]) shl (8 * i))
  r.pos += 4

proc getF32*(r: var NetReader; ok: var bool): float32 =
  cast[float32](r.getU32(ok))

proc getStr*(r: var NetReader; ok: var bool): string =
  let length = r.getU16(ok).int
  if not ok or r.pos + length > r.data.len:
    ok = false
    return ""
  result = r.data[r.pos ..< r.pos + length]
  r.pos += length

# ---------------------------------------------------------------------------
# Message headers
# ---------------------------------------------------------------------------

proc msgKind*(data: string): NetMsgKind =
  ## Tag byte of a raw message (nmNone when empty/unknown).
  if data.len == 0:
    return nmNone
  let raw = uint8(data[0])
  if raw > ord(high(NetMsgKind)):
    return nmNone
  NetMsgKind(raw)

proc newMessage(kind: NetMsgKind): NetWriter =
  result.data = ""
  result.putU8(uint8(ord(kind)))

# ---------------------------------------------------------------------------
# Hello / Bye
# ---------------------------------------------------------------------------

proc encodeHello*(room: string = ""): string =
  ## `room` is the party token ("4EKQ"): the first player in gets one
  ## generated by the server and shares it out-of-band; the others pass it
  ## so they land in the same party.
  var w = newMessage(nmHello)
  w.putU8(NetProtocolVersion)
  w.putStr(room)
  result = w.data

proc decodeHello*(data: string; room: var string): bool =
  ## True when the message is a compatible Hello; `room` is the token the
  ## client asked for ("" = "give me a new party / first player in").
  var r = NetReader(data: data, pos: 1)
  var ok = true
  let version = r.getU8(ok)
  room = r.getStr(ok)
  result = ok and version == NetProtocolVersion

proc decodeHello*(data: string): bool =
  ## Version-only check (used by the protocol round-trip test).
  var room: string
  decodeHello(data, room)

proc encodeBye*(): string =
  newMessage(nmBye).data

# ---------------------------------------------------------------------------
# Input (client -> host, unreliable)
# ---------------------------------------------------------------------------

proc encodeInput*(seqNo: uint32; dx, dy: float32): string =
  var w = newMessage(nmInput)
  w.putU32(seqNo)
  w.putF32(dx)
  w.putF32(dy)
  result = w.data

proc decodeInput*(data: string; seqNo: var uint32;
                  dx, dy: var float32): bool =
  var r = NetReader(data: data, pos: 1)
  var ok = true
  seqNo = r.getU32(ok)
  dx = r.getF32(ok)
  dy = r.getF32(ok)
  result = ok

# ---------------------------------------------------------------------------
# Welcome / LevelStart (host -> client, reliable)
# ---------------------------------------------------------------------------

type
  NetWelcome* = object
    slot*: uint8 ## player slot assigned to this client
    playerCount*: uint8
    levelIndex*: uint8
    levelCount*: uint8
    lives*: uint8
    diamondScore*: uint16
    timeBonusPerSecond*: uint16
    room*: string ## the party token this session belongs to

proc encodeWelcome*(w: NetWelcome): string =
  var w2 = newMessage(nmWelcome)
  w2.putU8(NetProtocolVersion)
  w2.putU8(w.slot)
  w2.putU8(w.playerCount)
  w2.putU8(w.levelIndex)
  w2.putU8(w.levelCount)
  w2.putU8(w.lives)
  w2.putU16(w.diamondScore)
  w2.putU16(w.timeBonusPerSecond)
  w2.putStr(w.room)
  result = w2.data

proc decodeWelcome*(data: string; w: var NetWelcome): bool =
  var r = NetReader(data: data, pos: 1)
  var ok = true
  let version = r.getU8(ok)
  w.slot = r.getU8(ok)
  w.playerCount = r.getU8(ok)
  w.levelIndex = r.getU8(ok)
  w.levelCount = r.getU8(ok)
  w.lives = r.getU8(ok)
  w.diamondScore = r.getU16(ok)
  w.timeBonusPerSecond = r.getU16(ok)
  w.room = r.getStr(ok)
  result = ok and version == NetProtocolVersion

proc encodeLevelStart*(levelIndex: uint8; playerCount: uint8): string =
  var w = newMessage(nmLevelStart)
  w.putU8(levelIndex)
  w.putU8(playerCount)
  result = w.data

proc decodeLevelStart*(data: string; levelIndex: var uint8;
                       playerCount: var uint8): bool =
  var r = NetReader(data: data, pos: 1)
  var ok = true
  levelIndex = r.getU8(ok)
  playerCount = r.getU8(ok)
  ok

# ---------------------------------------------------------------------------
# Terrain grid (host -> client, reliable, only when it changes)
# ---------------------------------------------------------------------------

proc encodeTerrain*(grid: openArray[uint32]; width, height: int): string =
  ## One 32-bit cell code per cell (see world.nim: kind + grain mask for
  ## refined sand). A 16-bit code could not hold 16 mask bits *and* a
  ## marker bit without colliding with one of them.
  var w = newMessage(nmTerrain)
  w.putU16(uint16(width))
  w.putU16(uint16(height))
  for code in grid:
    w.putU32(code)
  result = w.data

proc decodeTerrain*(data: string; grid: var seq[uint32];
                    width, height: var int): bool =
  var r = NetReader(data: data, pos: 1)
  var ok = true
  width = r.getU16(ok).int
  height = r.getU16(ok).int
  if not ok or width <= 0 or height <= 0 or
      data.len < 1 + 4 + width * height * 4:
    return false
  grid = newSeq[uint32](width * height)
  for index in 0 ..< grid.len:
    grid[index] = r.getU32(ok)
  result = ok

# ---------------------------------------------------------------------------
# Events (host -> client, reliable): transient UI lines
# ---------------------------------------------------------------------------

proc encodeEvent*(text: string; duration: float32): string =
  var w = newMessage(nmEvent)
  w.putF32(duration)
  w.putStr(text)
  result = w.data

proc decodeEvent*(data: string; text: var string; duration: var float32): bool =
  var r = NetReader(data: data, pos: 1)
  var ok = true
  duration = r.getF32(ok)
  text = r.getStr(ok)
  result = ok

# ---------------------------------------------------------------------------
# State snapshot (host -> client, unreliable)
# ---------------------------------------------------------------------------

proc encodeState*(s: NetState): string =
  var w = newMessage(nmState)
  w.putU32(s.tick)
  w.putF32(s.timeLeft)
  w.putU32(s.score)
  w.putU16(s.collected)
  w.putU16(s.needed)
  w.putU8(s.levelIndex)
  w.putU8(uint8(s.phase))
  w.putU8(s.flags)
  w.putU16(uint16(s.heroes.len))
  for hero in s.heroes:
    w.putU8(hero.index)
    w.putU8(hero.character)
    w.putU8(hero.anim)
    w.putU8(hero.flags)
    w.putU8(hero.lives)
    w.putU8(hero.bombs)
    w.putI16(hero.x)
    w.putI16(hero.y)
    w.putF32(hero.vx)
    w.putF32(hero.vy)
    w.putF32(hero.respawnTimer)
    w.putF32(hero.invulnTimer)
    w.putU32(hero.inputSeq)
  w.putU16(uint16(s.boulders.len))
  for boulder in s.boulders:
    w.putU32(boulder.id)
    w.putU8(boulder.kind)
    w.putI16(boulder.x)
    w.putI16(boulder.y)
    w.putU16(boulder.angle)
  w.putU16(uint16(s.bombs.len))
  for bomb in s.bombs:
    w.putU32(bomb.id)
    w.putI16(bomb.x)
    w.putI16(bomb.y)
    w.putU8(bomb.state)
  w.putU16(uint16(s.gems.len))
  for gem in s.gems:
    w.putU32(gem.id)
    w.putI16(gem.x)
    w.putI16(gem.y)
  w.putU16(uint16(s.creatures.len))
  for creature in s.creatures:
    w.putU32(creature.id)
    w.putU8(creature.kind)
    w.putI16(creature.x)
    w.putI16(creature.y)
  w.putU8(if s.exitPresent: 1'u8 else: 0'u8)
  w.putI16(s.exitX)
  w.putI16(s.exitY)
  result = w.data

proc decodeState*(data: string; s: var NetState): bool =
  var r = NetReader(data: data, pos: 1)
  var ok = true
  s = NetState()
  s.tick = r.getU32(ok)
  s.timeLeft = r.getF32(ok)
  s.score = r.getU32(ok)
  s.collected = r.getU16(ok)
  s.needed = r.getU16(ok)
  s.levelIndex = r.getU8(ok)
  s.phase = r.getU8(ok)
  s.flags = r.getU8(ok)
  let heroCount = r.getU16(ok).int
  for _ in 0 ..< heroCount:
    var hero: NetHero
    hero.index = r.getU8(ok)
    hero.character = r.getU8(ok)
    hero.anim = r.getU8(ok)
    hero.flags = r.getU8(ok)
    hero.lives = r.getU8(ok)
    hero.bombs = r.getU8(ok)
    hero.x = r.getI16(ok)
    hero.y = r.getI16(ok)
    hero.vx = r.getF32(ok)
    hero.vy = r.getF32(ok)
    hero.respawnTimer = r.getF32(ok)
    hero.invulnTimer = r.getF32(ok)
    hero.inputSeq = r.getU32(ok)
    s.heroes.add(hero)
  let boulderCount = r.getU16(ok).int
  for _ in 0 ..< boulderCount:
    var boulder: NetBoulder
    boulder.id = r.getU32(ok)
    boulder.kind = r.getU8(ok)
    boulder.x = r.getI16(ok)
    boulder.y = r.getI16(ok)
    boulder.angle = r.getU16(ok)
    s.boulders.add(boulder)
  let bombCount = r.getU16(ok).int
  for _ in 0 ..< bombCount:
    var bomb: NetBomb
    bomb.id = r.getU32(ok)
    bomb.x = r.getI16(ok)
    bomb.y = r.getI16(ok)
    bomb.state = r.getU8(ok)
    s.bombs.add(bomb)
  let gemCount = r.getU16(ok).int
  for _ in 0 ..< gemCount:
    var gem: NetGem
    gem.id = r.getU32(ok)
    gem.x = r.getI16(ok)
    gem.y = r.getI16(ok)
    s.gems.add(gem)
  let creatureCount = r.getU16(ok).int
  for _ in 0 ..< creatureCount:
    var creature: NetCreature
    creature.id = r.getU32(ok)
    creature.kind = r.getU8(ok)
    creature.x = r.getI16(ok)
    creature.y = r.getI16(ok)
    s.creatures.add(creature)
  s.exitPresent = r.getU8(ok) != 0
  s.exitX = r.getI16(ok)
  s.exitY = r.getI16(ok)
  # The reader must land exactly on the end of the message. Without this a
  # desynchronised field (e.g. a truncated entity count) can "decode"
  # cleanly into nonsense.
  result = ok and r.atEnd()

# ---------------------------------------------------------------------------
# Terrain diff (host -> client, reliable): only the cells that changed
# ---------------------------------------------------------------------------

type
  NetCellChange* = object
    index*: uint16 ## y * width + x in the cave grid
    code*: uint32 ## same 32-bit codes as the terrain grid

const
  ## A dug cell costs 6 bytes; cap a single diff message so a huge blast
  ## is spread over several ticks instead of one oversized datagram.
  NetMaxTerrainChanges* = 255

proc encodeTerrainDiff*(changes: openArray[NetCellChange]): string =
  var w = newMessage(nmTerrainDiff)
  w.putU16(uint16(changes.len))
  for change in changes:
    w.putU16(change.index)
    w.putU32(change.code)
  result = w.data

proc decodeTerrainDiff*(data: string; changes: var seq[NetCellChange]): bool =
  var r = NetReader(data: data, pos: 1)
  var ok = true
  let count = r.getU16(ok).int
  if not ok or count > NetMaxTerrainChanges:
    return false
  changes.setLen(0)
  for _ in 0 ..< count:
    var change: NetCellChange
    change.index = r.getU16(ok)
    change.code = r.getU32(ok)
    if not ok:
      return false
    changes.add(change)
  result = ok

# ---------------------------------------------------------------------------
# Particle bursts (host -> client, unreliable)
# ---------------------------------------------------------------------------

const
  ## Codes start at 1: 0 is the "unknown/none" sentinel (fxCode returns it
  ## for an unregistered config, and the host drops those).
  FxDustPuff* = 1'u8
  FxGemSparkle* = 2'u8
  FxExplosion* = 3'u8

proc fxCode*(configName: string): uint8 =
  ## Particle config -> wire code (0 when unknown).
  case configName
  of "DustPuff": FxDustPuff
  of "GemSparkle": FxGemSparkle
  of "Explosion": FxExplosion
  else: 0'u8

proc fxConfig*(code: uint8): string =
  ## Wire code -> particle config ("" when unknown).
  case code
  of FxDustPuff: "DustPuff"
  of FxGemSparkle: "GemSparkle"
  of FxExplosion: "Explosion"
  else: ""

proc encodeFx*(code: uint8; x, y: int16; count: uint8): string =
  var w = newMessage(nmFx)
  w.putU8(code)
  w.putI16(x)
  w.putI16(y)
  w.putU8(count)
  result = w.data

proc decodeFx*(data: string; code: var uint8; x, y: var int16;
               count: var uint8): bool =
  var r = NetReader(data: data, pos: 1)
  var ok = true
  code = r.getU8(ok)
  x = r.getI16(ok)
  y = r.getI16(ok)
  count = r.getU8(ok)
  result = ok

# ---------------------------------------------------------------------------
# Bounded receive helper
# ---------------------------------------------------------------------------

proc withinLimit*(data: string; limit: int): bool =
  ## Rejects oversized/empty datagrams before decoding.
  data.len > 0 and data.len <= limit
