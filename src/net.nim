## Rockrun networked multiplayer (host-authoritative, listen server).
##
## One player's process runs the authoritative simulation (host); up to
## three more clients connect over ENet reliable-UDP. Clients send one
## input line per tick and render the host's state snapshots.
##
## Design notes:
##  * Host-authoritative: the host owns the physics world, the score and
##    the timers. Clients never simulate the shared world, so no
##    determinism is required (Box2D/LiquidFun is not reproducible across
##    machines anyway).
##  * Two channels: channel 0 is reliable for control messages (hello,
##    welcome, terrain, events) and channel 1 is unreliable for the
##    per-tick input/state streams, so a dropped snapshot never stalls a
##    level load or a chat line.
##  * Snapshot path: the host packs the whole world every tick and sends
##    it to every client. It is a few hundred bytes for a full cave, so
##    "latest snapshot wins" is fine.
##  * The module never touches ORX physics directly except through
##    world.nim helpers, and only the host runs contacts/creatures/amoeba.

import std/[algorithm, math, os, options, random, sets, strutils, tables]
import norx
import enet
import game
import netproto
import world
import creatures
import movement

const
  NetMaxPeers = 4 ## total players including the host
  ControlChannel = 0
  StateChannel = 1
  NetTickRate* = 60.0'f32
  ## Snapshots above this size are dropped rather than split.
  NetMaxMessageSize* = 8192
  ## The full terrain grid is the one message that grows with the cave: a
  ## 32-bit cell code means 4 bytes per cell, so Level 9 (88x50) needs
  ## ~17.6 KB. ENet fragments and reassembles reliable packets for us, so
  ## the grid just needs a bigger own limit.
  NetMaxTerrainMessageSize* = 65535
  ## How long a client keeps retrying the initial handshake.
  NetConnectTimeoutMs = 5000

type
  NetRole* = enum
    nrOff ## local single-machine play, no networking
    nrHost ## authoritative listen server (this process also plays)
    nrClient ## remote client rendering the host's world

  NetSession* = object
    role*: NetRole
    host*: NetHost ## server host (nrHost) or client host (nrClient)
    peer: ptr ENetPeer ## our connection (nrClient)
    slot*: int ## local player slot
    playerCount*: int
    connected*: bool
    tick*: uint32
    lastStateTick*: uint32
    lastInputSeq*: uint32
    connectStarted*: float32
    lastSnapshotSize*: int
    snapshotsReceived*: int
    inputsSent*: int
    snapshotsSent*: int
    fxSent*: int
    fxReceived*: int
    terrainDiffs*: int
    clientKeyBlocked*: int
    ## Host side: remote peers and the slot each plays.
    peers*: Table[int, ptr ENetPeer]
    ## Slots whose peer has the full terrain grid for the current cave.
    terrainAcked*: Table[int, bool]
    dedicated*: bool ## headless server: no local player, slot 0 is free
    ## Host: per-slot sequence number of the last client input applied.
    appliedInputSeq*: Table[int, uint32]
    ## Latest state received (client) for HUD/rendering.
    state*: NetState
    ## Input actions queued from the local player (client).
    pendingText*: seq[string]
    error*: string

var session*: NetSession

var hostRoundResetRequested* = false
  ## A dedicated server set this when the last client left: rockrun.nim
  ## reloads the cave and holds the clock until a new party starts.

var roomToken* = ""
  ## Party token for this host ("4EKQ"). Set by --token, or generated on
  ## the first join. Clients must present the same token in their Hello;
  ## a mismatch is rejected with Bye.

const
  ## Unambiguous alphabet (no 0/O/1/I/L): the token is read out loud or
  ## typed off a screenshot.
  RoomAlphabet = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"
  RoomTokenLength = 4

proc generateRoomToken*(): string =
  ## 4 characters from a 31-symbol alphabet (~920k combinations): short
  ## enough to say out loud, long enough that a stranger cannot guess a
  ## party on a public server.
  result = ""
  for _ in 0 ..< RoomTokenLength:
    result.add(RoomAlphabet[rand(RoomAlphabet.len - 1)])

var clientRoom* = ""
  ## Token a client presents when joining (--token); "" means "let the
  ## server hand me one".

var roomTokenSet* = false
  ## True when the token came from --token / the host: do not regenerate.
var pendingFx: seq[string]
  ## Bursts recorded during the current tick, flushed with the snapshot.

# Host-side stable entity ids. A destroyed body's pointer can be reused by
# the allocator, so a bare pointer is not a usable id across frames: the
# host hands out monotonic ids and remembers which object owns which.
var
  nextEntityId = 1'u32
  boulderIds: Table[pointer, uint32]
  gemIds: Table[pointer, uint32]
  creatureIds: Table[pointer, uint32]
  bombIds: Table[pointer, uint32]

# Host-side terrain shadow: the grid the clients were last told about.
# Compared against the live world each tick; only changed cells are sent.
var hostTerrainGrid: seq[uint32]

# Client-side prediction of the local hero's movement.
#
# The host is still authoritative, but waiting a round trip before your own
# hero moves feels laggy (it is very visible on a LAN). So the client
# applies its own input immediately (a simple dead-reckoned position
# integration, no physics), remembers the inputs it sent, and reconciles
# when the host's snapshot arrives:
#   * the snapshot says which input sequence the host has applied;
#   * the host's position for our hero is the TRUTH at that sequence;
#   * we re-apply the still-unacknowledged inputs on top of it.
# Small differences are smoothed over a few frames, large ones (a wall, a
# respawn, a push) snap immediately.
const
  NetPredictionMaxError = 24.0'f32 ## snap instead of smoothing above this
  NetPredictionSmooth = 0.35'f32 ## fraction of the remaining error per tick
  ## Inputs kept for replay: at 60 Hz this is 1 s of history, far more than
  ## any plausible round trip.
  NetPredictionHistory = 60

type
  PredictedInput* = object
    seqNo*: uint32
    dx*, dy*: float32

var
  ## Inputs sent but not yet acknowledged by the host, oldest first.
  pendingInputs: seq[PredictedInput]
  ## Visual correction still to be applied to the local hero:
  ## (predicted - authoritative) at the last reconciliation.
  predictionError*: tuple[x, y: float32]
  predictAccum: float32
  ## Fixed-timestep accumulator for the local prediction. A frame can be
  ## 8 ms or 30 ms; the host simulates at a fixed 60 Hz, so the client must
  ## integrate the same step length or the two drift apart and every
  ## snapshot would be a correction.
  ## Diagnostics.
  predictionCorrections*: int
  predictionSnaps*: int
  predictionMaxError*: float32

# Delayed delivery when ROCKRUN_NET_LAG is set: {dueTick, data}.
var
  delayedStates: seq[tuple[dueTick: uint32, data: string]]
  delayedInputs: seq[tuple[dueTick: uint32, data: string, peer: ptr ENetPeer]]
  lagClock: uint32
  ## Monotonic frame counter for the latency simulation. NOT the world tick:
  ## a client's currentTick() is lastStateTick, which stays 0 until the
  ## first snapshot is applied - scheduling a delay against it deadlocks
  ## (the first snapshot is delayed forever).

# Client-side: snapshot id -> the local object drawing it.
var
  clientBoulders: Table[uint32, ptr orxOBJECT]
  clientGems: Table[uint32, ptr orxOBJECT]
  clientCreatures: Table[uint32, ptr orxOBJECT]
  clientBombs: Table[uint32, ptr orxOBJECT]

proc entityId(table: var Table[pointer, uint32];
              obj: ptr orxOBJECT): uint32 =
  ## Stable id of an object for as long as it lives.
  let key = cast[pointer](obj)
  if table.hasKey(key):
    return table[key]
  result = nextEntityId
  inc nextEntityId
  table[key] = result

proc forgetDeadIds(table: var Table[pointer, uint32]) =
  ## Drops ids whose objects are gone so the tables stay bounded. Called
  ## once per host tick after the world flushed its deletions.
  var doomed: seq[pointer]
  for key in table.keys:
    let obj = cast[ptr orxOBJECT](key)
    if obj == nil or world.isDestroyed(obj):
      doomed.add(key)
  for key in doomed:
    table.del(key)

proc resetClientEntities() =
  ## Client: forget every replicated entity (level change / teardown).
  clientBoulders.clear()
  clientGems.clear()
  clientCreatures.clear()
  clientBombs.clear()

proc reconcileBoulders(s: NetState) =
  ## Client: create/move/destroy boulders so the local scene matches the
  ## snapshot. Physics is off on a client, so placing bodies is enough.
  var seen = initHashSet[uint32]()
  for entry in s.boulders:
    seen.incl(entry.id)
    var obj = clientBoulders.getOrDefault(entry.id, nil)
    if obj == nil or world.isDestroyed(obj):
      obj = objectCreateFromConfig(world.boulderConfigFor(entry.kind))
      if obj == nil:
        continue
      world.boulders.add(obj)
      clientBoulders[entry.id] = obj
    discard obj.setWorldPosition(newVector(
      dequantise(entry.x), dequantise(entry.y), world.BoulderZ))
    discard obj.setWorldRotation(dequantiseAngle(entry.angle))

  var doomed: seq[uint32]
  for id in clientBoulders.keys:
    if id notin seen:
      doomed.add(id)
  for id in doomed:
    let obj = clientBoulders[id]
    clientBoulders.del(id)
    world.destroyObject(obj)

proc reconcileGems(s: NetState) =
  var seen = initHashSet[uint32]()
  for entry in s.gems:
    seen.incl(entry.id)
    var obj = clientGems.getOrDefault(entry.id, nil)
    if obj == nil or world.isDestroyed(obj):
      obj = objectCreateFromConfig("Diamond")
      if obj == nil:
        continue
      discard obj.addFX("SparkleFX")
      world.gems.add(obj)
      clientGems[entry.id] = obj
    discard obj.setWorldPosition(newVector(
      dequantise(entry.x), dequantise(entry.y), world.GemZ))
  var doomed: seq[uint32]
  for id in clientGems.keys:
    if id notin seen:
      doomed.add(id)
  for id in doomed:
    let obj = clientGems[id]
    clientGems.del(id)
    world.destroyObject(obj)

proc reconcileBombs(s: NetState) =
  ## Client: show the bomb pickups lying in the cave and the planted ones
  ## (the fuse countdown itself is the host's; the client just draws them).
  var seen = initHashSet[uint32]()
  for entry in s.bombs:
    seen.incl(entry.id)
    var obj = clientBombs.getOrDefault(entry.id, nil)
    if obj == nil or world.isDestroyed(obj):
      let config = if entry.state == 1'u8: "Bomb" else: "Bomb Pickup"
      obj = objectCreateFromConfig(config)
      if obj == nil:
        continue
      clientBombs[entry.id] = obj
      if entry.state == 0'u8:
        world.bombsPicked.add(obj)
    discard obj.setWorldPosition(newVector(
      dequantise(entry.x), dequantise(entry.y), world.BombZ))
  var doomed: seq[uint32]
  for id in clientBombs.keys:
    if id notin seen:
      doomed.add(id)
  for id in doomed:
    let obj = clientBombs[id]
    clientBombs.del(id)
    let idx = world.bombsPicked.find(obj)
    if idx >= 0:
      world.bombsPicked.delete(idx)
    world.destroyObject(obj)

proc reconcileCreatures(s: NetState) =
  var seen = initHashSet[uint32]()
  for entry in s.creatures:
    seen.incl(entry.id)
    var obj = clientCreatures.getOrDefault(entry.id, nil)
    if obj == nil or world.isDestroyed(obj):
      let kind = (if entry.kind == 0'u8: ckFirefly else: ckButterfly)
      obj = objectCreateFromConfig(
        if kind == ckFirefly: "Firefly" else: "Butterfly")
      if obj == nil:
        continue
      discard obj.addFX("SparkleFX")
      creatures.creatures.add(Creature(obj: obj, kind: kind))
      clientCreatures[entry.id] = obj
    discard obj.setWorldPosition(newVector(
      dequantise(entry.x), dequantise(entry.y), world.CreatureZ))
  var doomed: seq[uint32]
  for id in clientCreatures.keys:
    if id notin seen:
      doomed.add(id)
  for id in doomed:
    let obj = clientCreatures[id]
    clientCreatures.del(id)
    for i in countdown(creatures.creatures.high, 0):
      if creatures.creatures[i].obj == obj:
        creatures.creatures.delete(i)
    world.destroyObject(obj)

proc reconcileExit(s: NetState) =
  if not s.exitPresent:
    return
  if world.exitObject == nil or world.isDestroyed(world.exitObject):
    world.exitObject = objectCreateFromConfig("Exit")
  if world.exitObject != nil:
    discard world.exitObject.setWorldPosition(newVector(
      dequantise(s.exitX), dequantise(s.exitY), world.ExitZ))

let netDiag* = getEnv("ROCKRUN_NET_DIAG") != ""
  ## ROCKRUN_NET_DIAG=1 prints per-second snapshot/sand diagnostics; the
  ## loopback smoke test (tools/test_net.sh) greps them.

let dumpTick = (block:
  let v = getEnv("ROCKRUN_NET_DUMP")
  if v == "": 0'u32 else: (try: parseUInt(v).uint32 except ValueError: 0'u32))
  ## Test hook: write the terrain grid to /tmp/rockrun-grid-<who>.txt at
  ## this tick so host and client grids can be diffed.

proc wrappedDegrees(radians: float32): int =
  ## Rotation folded into [0, 360): a boulder that has rolled two full turns
  ## reads 18 rad here but 5.43 rad on the client, which is the same picture
  ## - the snapshot carries a wrapped turn (quantiseAngle).
  const FullTurn = 2.0'f32 * PI
  var turns = radians / FullTurn
  turns = turns - floor(turns)
  result = (turns * 360.0'f32).round.int mod 360

proc dumpBoulders(who: string) =
  ## Boulder id/position/rotation lines, for comparing host and client.
  var text = ""
  for boulder in world.boulders:
    if boulder == nil or world.isDestroyed(boulder):
      continue
    let p = boulder.getWorldPosition()
    text.add($(quantise(p.fX)) & "," & $(quantise(p.fY)) & " a=" &
             $(wrappedDegrees(boulder.getWorldRotation())) & "\n")
  writeFile("/tmp/rockrun-boulders-" & who & ".txt", text)

proc dumpGrid(who: string; withBoulders = true) =
  var text = ""
  for code in world.terrainGrid():
    text.add($code & " ")
  writeFile("/tmp/rockrun-grid-" & who & ".txt", text)
  # Live grain objects, sorted: the grid says what *should* be there, this
  # says what actually is.
  var grains = world.liveGrainPositions()
  grains.sort()
  var gtext = "count=" & $grains.len & "\n"
  for g in grains:
    gtext.add(g & "\n")
  writeFile("/tmp/rockrun-grains-" & who & ".txt", gtext)
  if withBoulders:
    dumpBoulders(who)
  echo "NETDIAG dump ", who, " cell(1,2) code=",
       world.terrainGrid()[2 * world.worldW + 1],
       " mask=", world.grainMask(1, 2),
       " count=", world.grainCounts[2 * world.worldW + 1],
       " liveGrains=", gtext.splitLines()[0]


let netCrushTick* = (block:
  let v = getEnv("ROCKRUN_NET_CRUSH")
  if v == "": 0'u32 else: (try: parseUInt(v).uint32 except ValueError: 0'u32))
  ## Test hook: this many ticks AFTER the first client joins, drop a
  ## boulder onto a player slot so the crush rule can be exercised in a
  ## networked run (tools/test_net.sh). ROCKRUN_NET_CRUSH_SLOT selects the
  ## victim (default 1 = the client). Relative, because the host's own
  ## tick already runs while it waits for players.

proc crushSlot(): int =
  let v = getEnv("ROCKRUN_NET_CRUSH_SLOT", "1")
  try: parseInt(v) except ValueError: 1

proc hostCrushProbe*(): bool =
  ## Drops boulders[0] straight onto the chosen hero and logs what happens.
  ## The victim is pinned (input forced to zero) so an auto-walking test
  ## hero cannot run out from under the dropped boulder. Run it without
  ## ROCKRUN_NET_WALK: a hero that has walked into a tunnel has brick or
  ## dirt above it and the boulder never reaches it.
  let slot = crushSlot()
  if slot >= world.players.len or world.players[slot].obj == nil:
    if netDiag:
      echo "NETDIAG crush: slot ", slot, " not ready (players=",
           world.players.len, ")"
    return false
  if world.boulders.len == 0:
    return false
  # The hero must be alive and not invulnerable, or the drop proves nothing.
  if world.players[slot].down or world.players[slot].invulnTimer > 0.0:
    return false
  let hero = world.players[slot]
  let hp = hero.obj.getWorldPosition()
  let boulder = world.boulders[0]
  # ROCKRUN_NET_CRUSH_LIVES=<n> sets the victim's lives first, so one crush
  # can take the last life (the out-of-lives path).
  let forcedLives = getEnv("ROCKRUN_NET_CRUSH_LIVES", "")
  if forcedLives != "":
    try:
      world.players[slot].lives = parseInt(forcedLives)
      gs.runLives[slot] = parseInt(forcedLives)
    except ValueError:
      discard
  discard boulder.setWorldPosition(newVector(hp.fX, hp.fY - 20.0'f32,
                                             world.BoulderZ))
  discard boulder.setSpeed(newVector(0.0'f32, 420.0'f32, 0.0'f32))
  # Pin the victim: with the test's auto-walk on, a walking hero can run
  # out from under the dropped boulder before it lands.
  movement.movementOverride[slot] = options.some((0.0'f32, 0.0'f32))
  echo "NETDIAG hook: ROCKRUN_NET_CRUSH moved boulders[0] (the topmost " &
       "boulder) onto slot ", slot, " and dropped it (it will look like a " &
       "boulder teleported to a spawn) - test hook only"
  echo "NETDIAG crush: dropped boulder on slot ", slot, " phase=", gs.phase,
       " lives=", hero.lives, " invuln=", hero.invulnTimer,
       " respawn=", hero.respawnTimer, " down=", hero.down,
       " heroPos=", hp.fX, ",", hp.fY,
       " boulderKind=", objectKind(boulder), " mass=", boulder.getMass()
  true

let netPredictOn = getEnv("ROCKRUN_NET_NOPREDICT") == ""
  ## Test hook: ROCKRUN_NET_NOPREDICT=1 disables client-side prediction so
  ## the old round-trip behaviour can be compared against it.

let netAmoebaTick* = (block:
  let v = getEnv("ROCKRUN_NET_AMOEBA")
  if v == "": 0'u32 else: (try: parseUInt(v).uint32 except ValueError: 0'u32))
  ## Test hook: on the host, force the amoeba "too big" conversion (all
  ## amoeba cells become boulders) this many ticks after the first client
  ## joins.

let netAmoebaGrowTick* = (block:
  let v = getEnv("ROCKRUN_NET_AMOEBA_GROW")
  if v == "": 0'u32 else: (try: parseUInt(v).uint32 except ValueError: 0'u32))
  ## Test hook: on the host, grow the amoeba colony to its limit this many
  ## ticks after the first client joins (it then turns into boulders on the
  ## next amoeba tick).

let netLagTicks* = (block:
  let v = getEnv("ROCKRUN_NET_LAG")
  if v == "": 0 else: (try: parseInt(v) except ValueError: 0))
  ## Test hook: simulate WAN latency by holding incoming snapshots/inputs
  ## for this many ticks before processing them, so client-side prediction
  ## can be measured (loopback RTT is ~0 and hides the effect).

let netClientKeyTick* = (block:
  let v = getEnv("ROCKRUN_NET_CLIENT_KEY")
  if v == "": 0'u32 else: (try: parseUInt(v).uint32 except ValueError: 0'u32))
  ## Test hook: on a client, fire the Pause key once at this tick.

let netQuitTick* = (block:
  let v = getEnv("ROCKRUN_NET_QUIT")
  if v == "": 0'u32 else: (try: parseUInt(v).uint32 except ValueError: 0'u32))
  ## Test hook: quit (the same path as pressing Esc) this many world ticks
  ## AFTER the session came up (connect or host start), so the Bye-on-quit
  ## handshake can be scripted. Relative: a dedicated server's tick count
  ## is already large by the time a client joins.


let netSpinTest* = getEnv("ROCKRUN_NET_SPIN") != ""
  ## ROCKRUN_NET_SPIN=1 spins world.boulders[0] every tick (the topmost
  ## boulder in cave 1, at row 4 next to a diamond) so rotation replication
  ## is observable in the loopback test. It is a TEST HOOK: without the env
  ## var set nothing spins.
  ## ROCKRUN_NET_SPIN=1 rotates a boulder on the host every tick so the
  ## rotation-replication path can be verified without a rolling cave.

let netDiagWalk* = getEnv("ROCKRUN_NET_WALK") != ""
  ## ROCKRUN_NET_WALK=1 makes the local hero walk right (client: sent as
  ## input, host: applied to slot 0), so the input and terrain paths can
  ## be exercised without a human at the keyboard.

proc netActive*(): bool {.inline.} =
  ## True when a network session (host or client) is running.
  session.role in {nrHost, nrClient}

proc isHost*(): bool {.inline.} = session.role == nrHost
proc isClient*(): bool {.inline.} = session.role == nrClient

proc currentTick*(): uint32 {.inline.} =
  ## The world tick, on either side: the host's own counter, or (client)
  ## the tick of the last snapshot it applied.
  if isHost(): session.tick else: session.lastStateTick

var firstPeerTick = 0'u32
  ## Host tick at which the first client joined (see peerAgeTicks). Test
  ## hooks that poke the world (the crush probe, the amoeba conversion) are
  ## timed from here: the host's own tick already runs while it waits for
  ## players, so an absolute tick raced the client's arrival.
  ##

var sessionFrames = 0'u32
  ## Frames since the session came up. A frame counter, not the world
  ## tick: a client's currentTick() (lastStateTick) is 0 until the first
  ## snapshot arrives, so a tick-based age would look enormous right after
  ## the handshake.

proc sessionAgeFrames*(): uint32 {.inline.} =
  ## Frames since the session started (0 while there is none yet).
  sessionFrames

proc peerAgeTicks*(): uint32 {.inline.} =
  ## Host: ticks since the first client joined (0 while nobody is in).
  ## Test hooks time themselves from this, not from the host's absolute
  ## tick, which already runs while the server waits for players.
  if session.peers.len == 0:
    return 0'u32
  if firstPeerTick == 0'u32:
    firstPeerTick = max(1'u32, session.tick)
  session.tick - firstPeerTick

proc stop*() =
  ## Tears the session down and frees the ENet host. Tells the far side
  ## first: a client sends Bye so the host drops it at once instead of
  ## waiting for the ENet timeout, and a host sends Bye to every client.
  if session.host != nil:
    let bye = encodeBye()
    var peers: seq[ptr ENetPeer]
    if session.peer != nil:
      peers.add(session.peer)
    for _, peer in session.peers:
      peers.add(peer)
    for peer in peers:
      discard peer.send(bye, channel = ControlChannel, reliable = true)
    # Flush BEFORE disconnecting: disconnectNow resets the peer and drops
    # whatever is still queued, so the Bye would never reach the wire.
    if peers.len > 0:
      session.host.flush()
      for peer in peers:
        peer.disconnectNow()
  resetClientEntities()
  world.burstSink = nil
  pendingFx.setLen(0)
  if session.host != nil:
    session.host.close()
    session.host = nil
  # Keep the error text: the caller (and the client HUD) reads it after the
  # teardown - resetting the whole session here used to wipe it.
  let keptError = session.error
  sessionFrames = 0'u32
  firstPeerTick = 0'u32
  session = NetSession()
  session.error = keptError
  enetShutdown()

proc lastError*(): string =
  ## Why the last session ended ("" when it is still running).
  session.error

# ---------------------------------------------------------------------------
# Host: build a snapshot out of the live world
# ---------------------------------------------------------------------------

proc animCode(hero: Player): uint8 =
  ## 0 idle, 1 run, 2 dig - matches movement.playAnim's names.
  case hero.currentAnim
  of "Run": 1'u8
  of "Dig": 2'u8
  else: 0'u8

proc buildState*(tick: uint32): NetState =
  ## Packs the current world into a snapshot. Only the host calls this.
  result.tick = tick
  result.timeLeft = gs.timeLeft
  result.score = uint32(max(0, gs.score))
  result.collected = uint16(clamp(gs.collected, 0, 65535))
  result.needed = uint16(clamp(gs.needed, 0, 65535))
  result.levelIndex = uint8(clamp(gs.levelIndex, 0, 255))
  result.phase = uint8(ord(gs.phase))
  if gs.exitOpen:
    result.flags = result.flags or NetStateFlagExitOpen
  if gs.levelCompleted:
    result.flags = result.flags or NetStateFlagLevelCompleted
  if gs.timeExpired:
    result.flags = result.flags or NetStateFlagTimeExpired

  for hero in world.players:
    if hero.obj == nil:
      # Out of lives: the game destroyed the hero object (world.killPlayer),
      # so there is no position to send. It still has to appear in the
      # snapshot, otherwise the client keeps drawing its last sprite
      # forever - a ghost hero standing in the cave.
      if hero.index >= 0 and hero.index < 4:
        result.heroes.add(NetHero(
          index: uint8(hero.index),
          character: uint8(clamp(hero.character, 0, 3)),
          lives: 0'u8,
          flags: NetHeroFlagDown))
      continue
    let position = hero.obj.getWorldPosition()
    let speed = hero.obj.getSpeed()
    var netHero = NetHero(
      index: uint8(clamp(hero.index, 0, 3)),
      character: uint8(clamp(hero.character, 0, 3)),
      anim: animCode(hero),
      lives: uint8(clamp(hero.lives, 0, 255)),
      bombs: uint8(clamp(gs.bombs[clamp(hero.index, 0, 3)], 0, 255)),
      x: quantise(position.fX),
      y: quantise(position.fY),
      vx: speed.fX,
      vy: speed.fY,
      respawnTimer: hero.respawnTimer,
      invulnTimer: hero.invulnTimer,
      inputSeq: session.appliedInputSeq.getOrDefault(hero.index, 0'u32))
    if hero.down:
      netHero.flags = netHero.flags or NetHeroFlagDown
    if hero.facing < 0:
      netHero.flags = netHero.flags or NetHeroFlagLeft
    if hero.invulnTimer > 0.0:
      netHero.flags = netHero.flags or NetHeroFlagInvuln
    if hero.respawnTimer > 0.0:
      netHero.flags = netHero.flags or NetHeroFlagRespawning
    result.heroes.add(netHero)

  for boulder in world.boulders:
    if world.isDestroyed(boulder):
      continue
    let position = boulder.getWorldPosition()
    result.boulders.add(NetBoulder(
      id: entityId(boulderIds, boulder),
      kind: world.netBoulderKind(boulder),
      x: quantise(position.fX),
      y: quantise(position.fY),
      angle: quantiseAngle(boulder.getWorldRotation())))

  for gem in world.gems:
    if world.isDestroyed(gem):
      continue
    let position = gem.getWorldPosition()
    result.gems.add(NetGem(
      id: entityId(gemIds, gem),
      x: quantise(position.fX),
      y: quantise(position.fY)))

  for bomb in world.bombsPicked:
    if world.isDestroyed(bomb):
      continue
    let position = bomb.getWorldPosition()
    result.bombs.add(NetBomb(
      id: entityId(bombIds, bomb),
      x: quantise(position.fX),
      y: quantise(position.fY),
      state: 0'u8))
  for planted in world.plantedBombs:
    if planted.obj == nil or world.isDestroyed(planted.obj):
      continue
    let position = planted.obj.getWorldPosition()
    result.bombs.add(NetBomb(
      id: entityId(bombIds, planted.obj),
      x: quantise(position.fX),
      y: quantise(position.fY),
      state: 1'u8))

  for creature in creatures.creatures:
    if creature.obj == nil or world.isDestroyed(creature.obj):
      continue
    let position = creature.obj.getWorldPosition()
    result.creatures.add(NetCreature(
      id: entityId(creatureIds, creature.obj),
      kind: (if creature.kind == ckFirefly: 0'u8 else: 1'u8),
      x: quantise(position.fX),
      y: quantise(position.fY)))

  if world.exitObject != nil and not world.isDestroyed(world.exitObject):
    let position = world.exitObject.getWorldPosition()
    result.exitPresent = true
    result.exitX = quantise(position.fX)
    result.exitY = quantise(position.fY)
  result

# ---------------------------------------------------------------------------
# Host: apply a client's input line to its hero
# ---------------------------------------------------------------------------

proc applyInput(slot: int; dx, dy: float32) =
  ## Routes a network player's input into the same movement path local
  ## players use.
  if slot < 0 or slot >= 4:
    return
  movement.movementOverride[slot] = options.some((dx, dy))

# ---------------------------------------------------------------------------
# Host: send helpers
# ---------------------------------------------------------------------------

proc onHostBurst(config: string; x, y: float32; count: int) =
  ## world.burstSink: the host's authoritative simulation spawned a burst,
  ## so the clients should see it too. Coalesced into one message per tick.
  let code = fxCode(config)
  if code == 0'u8 or count <= 0 or count > 255:
    return
  pendingFx.add(encodeFx(code, quantise(x), quantise(y), uint8(count)))

proc flushFx() =
  ## Host: ships the tick's bursts on the unreliable channel (a lost puff
  ## is not worth a reliable round trip).
  if pendingFx.len == 0 or session.host == nil or session.peers.len == 0:
    pendingFx.setLen(0)
    return
  for data in pendingFx:
    for _, peer in session.peers:
      discard peer.send(data, channel = StateChannel, reliable = false)
      inc session.fxSent
  pendingFx.setLen(0)

proc sendControl(peer: ptr ENetPeer; data: string;
                 limit = NetMaxMessageSize) =
  if peer == nil or data.len == 0 or data.len > limit:
    return
  discard peer.send(data, channel = ControlChannel, reliable = true)

proc sendState(peer: ptr ENetPeer; data: string) =
  if peer == nil or data.len == 0 or data.len > NetMaxMessageSize:
    return
  discard peer.send(data, channel = StateChannel, reliable = false)

proc broadcastControl(data: string) =
  if session.host == nil or data.len == 0 or data.len > NetMaxMessageSize:
    return
  session.host.broadcast(data, channel = ControlChannel, reliable = true)

proc sendFullTerrain(peer: ptr ENetPeer): bool =
  ## Sends the whole cave grid to one peer (join, or after a cave change).
  ## True when the message actually went out.
  if peer == nil:
    return false
  let grid = world.terrainGrid()
  if grid.len == 0:
    return false
  let data = encodeTerrain(grid, world.worldW, world.worldH)
  if data.len > NetMaxTerrainMessageSize:
    if netDiag:
      echo "NETDIAG terrain grid too big: ", data.len, " bytes for cave ",
           gs.levelIndex + 1
    return false
  sendControl(peer, data, NetMaxTerrainMessageSize)
  if netDiag:
    echo "NETDIAG full terrain ", data.len, " bytes to slot peer"
  result = true

proc resetTerrainSync() =
  ## Host: the cave changed - every peer needs the full grid again, and
  ## the diff baseline restarts from the new cave.
  hostTerrainGrid = world.terrainGrid()
  for slot in session.terrainAcked.keys:
    session.terrainAcked[slot] = false

proc sendTerrainDiffs() =
  ## Host: compares the live cave with the grid the clients know and sends
  ## the changed cells. Digging, blast damage and amoeba growth all move
  ## cells, so this is what lets a client see the host's terrain change.
  if not isHost() or session.host == nil or session.peers.len == 0:
    return
  let cellCount = world.worldW * world.worldH
  if cellCount == 0:
    return
  if hostTerrainGrid.len != cellCount:
    resetTerrainSync()
  let grid = world.terrainGrid()
  # Peers that joined since the last full send get the whole grid instead
  # of a diff they have no baseline for.
  for slot, peer in session.peers:
    if not session.terrainAcked.getOrDefault(slot, false):
      session.terrainAcked[slot] = sendFullTerrain(peer)
  var changes: seq[NetCellChange]
  for index in 0 ..< cellCount:
    if grid[index] != hostTerrainGrid[index]:
      changes.add(NetCellChange(index: uint16(index), code: grid[index]))
      if changes.len >= NetMaxTerrainChanges:
        break
  if changes.len == 0:
    return
  let data = encodeTerrainDiff(changes)
  for _, peer in session.peers:
    sendControl(peer, data)
  # Only the cells we actually sent become the new baseline; a cap hit
  # leaves the rest for the next tick.
  for change in changes:
    hostTerrainGrid[change.index] = change.code

# ---------------------------------------------------------------------------
# Start / stop
# ---------------------------------------------------------------------------

proc startHost*(port: uint16; playerCount = 1; dedicated = false): bool =
  ## Starts a listen server on `port`. A listen server also plays (slot 0 is
  ## the host's own hero); `dedicated` starts a headless party server with
  ## no local player, so slot 0 goes to the first client that joins.
  stop()
  try:
    enetInit()
    session.host = newEnetServer(port, maxPeers = 4, channels = 2)
  except NetError as e:
    session.error = e.msg
    return false
  session.role = nrHost
  session.dedicated = dedicated
  session.slot = 0
  session.playerCount = if dedicated: 0 else: playerCount
  session.connected = true
  sessionFrames = 0'u32
  if not dedicated:
    gs.joined[0] = true
  world.burstSink = onHostBurst
  resetTerrainSync()
  result = true

proc startClient*(host: string; port: uint16): bool =
  ## Starts a client and begins the handshake with `host`:`port`.
  stop()
  try:
    enetInit()
    session.host = newEnetClient(channels = 2)
    session.peer = session.host.connect(host, port, channels = 2)
  except NetError as e:
    session.error = e.msg
    return false
  session.role = nrClient
  session.connected = false
  session.connectStarted = 0.0
  result = true

# ---------------------------------------------------------------------------
# Client: apply a received state to the local world (visual only)
# ---------------------------------------------------------------------------

var
  dumpPending = false
  dumpBouldersDeferred = false

var clientDiagPending = false
  ## Set by applyState; the diagnostic is printed at end of frame, after
  ## the tick's terrain diffs were applied, so the numbers describe the
  ## same world state the host printed.

proc heroLives(): string =
  ## Host: "slot:lives" per hero, to see deaths in the diagnostics.
  result = ""
  for hero in world.players:
    if hero.obj == nil:
      result.add(" " & $hero.index & ":nil")
    else:
      result.add(" " & $hero.index & ":" & $hero.lives & ":" &
                 (if hero.down: "down" else: "up") & ":" &
                 (if hero.invulnTimer > 0.0: "inv" else: "ok"))

proc heroPositions(s: NetState): string =
  result = ""
  for hero in s.heroes:
    result.add(" [")
    result.add($hero.index)
    result.add("]=")
    result.add($(dequantise(hero.x).int))
    result.add(",")
    result.add($(dequantise(hero.y).int))

proc liveHeroObjects(): string =
  ## Client: which slots still have a hero sprite ("0=obj 1=nil").
  result = ""
  for hero in world.players:
    if result.len > 0:
      result.add(" ")
    result.add($hero.index & "=" &
               (if hero.obj != nil and not world.isDestroyed(hero.obj): "obj"
                else: "nil"))

proc emitClientDiag() =
  ## Client diagnostic, end of frame.
  if not clientDiagPending or not isClient():
    return
  clientDiagPending = false
  let s = session.state
  echo "NETDIAG client snapshots=", session.snapshotsReceived,
       " tick=", s.tick, " phase=", s.phase, " heroes=", s.heroes.len,
       " boulders=", s.boulders.len, " timeLeft=", s.timeLeft,
       " localPlayers=", world.players.len,
       " liveBoulders=", world.boulders.len, " liveGems=", world.gems.len,
       " trackB=", clientBoulders.len, " trackG=", clientGems.len,
       " slot=", session.slot, " heroObjs=", liveHeroObjects(),
       " heroes:", heroPositions(s),
       " fxRecv=", session.fxReceived,
       " sand=", world.sandCellCount(),
       " grains=", world.totalGrainCount(),
       " thash=", world.terrainHash(),
       " diffs=", session.terrainDiffs,
       " predCorr=", predictionCorrections,
       " predSnap=", predictionSnaps,
       " predMaxErr=", predictionMaxError.int,
       " pending=", pendingInputs.len

proc reconcileLocalHero(hero: ptr Player; netHero: NetHero;
                        authoritativeX, authoritativeY: float32) =
  ## Client-side prediction reconciliation for our own hero.
  ##
  ## The host's position is the truth *at the input sequence it echoes*.
  ## Drop every input the host has already consumed, then replay the ones
  ## still in flight on top of the host's position. That keeps the hero
  ## moving without waiting for the round trip while never letting the
  ## client's guess drift away from the simulation.
  let acked = netHero.inputSeq
  # Forget inputs the host has applied (and anything older).
  var firstPending = 0
  while firstPending < pendingInputs.len and
      pendingInputs[firstPending].seqNo <= acked:
    inc firstPending
  if firstPending > 0:
    pendingInputs = pendingInputs[firstPending .. ^1]
  # Replay what is still outstanding.
  var predictedX = authoritativeX
  var predictedY = authoritativeY
  for input in pendingInputs:
    predictedX += input.dx * PlayerSpeed / NetTickRate
    predictedY += input.dy * PlayerSpeed / NetTickRate
  let current = hero.obj.getWorldPosition()
  # The prediction has been running locally: compare where we drew the
  # hero against where the host's truth + replayed inputs says it is.
  let errorX = predictedX - current.fX
  let errorY = predictedY - current.fY
  let errorLen = sqrt(errorX * errorX + errorY * errorY)
  if errorLen > predictionMaxError:
    predictionMaxError = errorLen
  inc predictionCorrections
  if errorLen > NetPredictionMaxError:
    # A real disagreement (blocked by a wall, pushed by a boulder, a
    # respawn): trust the host immediately instead of smearing it out.
    inc predictionSnaps
    predictAccum = 0.0'f32
    discard hero.obj.setWorldPosition(newVector(predictedX, predictedY,
                                                current.fZ))
    predictionError = (0.0'f32, 0.0'f32)
  else:
    # Small disagreement: remember it and let the per-frame smoothing in
    # updatePrediction() absorb it, so the sprite glides instead of
    # popping.
    predictionError = (errorX, errorY)
    discard hero.obj.setWorldPosition(newVector(
      predictedX - errorX, predictedY - errorY, current.fZ))
  discard hero.obj.setSpeed(newVector(netHero.vx, netHero.vy, 0.0'f32))

proc updatePrediction*(deltaTime: float32) =
  ## Client, once per frame: absorb the last reconciliation's residual
  ## error so a correction glides in over a few frames.
  if predictionError.x == 0.0'f32 and predictionError.y == 0.0'f32:
    return
  if world.players.len == 0 or session.slot >= world.players.len:
    predictionError = (0.0'f32, 0.0'f32)
    return
  let hero = addr world.players[session.slot]
  if hero.obj == nil or world.isDestroyed(hero.obj):
    predictionError = (0.0'f32, 0.0'f32)
    return
  let stepX = predictionError.x * NetPredictionSmooth
  let stepY = predictionError.y * NetPredictionSmooth
  let position = hero.obj.getWorldPosition()
  discard hero.obj.setWorldPosition(newVector(position.fX + stepX,
                                              position.fY + stepY,
                                              position.fZ))
  predictionError.x -= stepX
  predictionError.y -= stepY
  if abs(predictionError.x) < 0.05'f32 and abs(predictionError.y) < 0.05'f32:
    predictionError = (0.0'f32, 0.0'f32)

proc applyState(s: NetState) =
  ## Client-side: mirror the host's world. Physics is not re-simulated -
  ## bodies are placed where the host says, so no determinism is needed.
  session.state = s
  session.lastStateTick = s.tick
  inc session.snapshotsReceived
  if dumpTick != 0 and s.tick == dumpTick:
    # Dumped at the END of this function (after the entities were placed)
    # but before any later snapshot of the same frame could overwrite it -
    # pollEvents drains the whole queue in one frame. Terrain is deferred
    # further, to end of frame, because the tick's diff may arrive in a
    # later poll.
    dumpBouldersDeferred = true
    dumpPending = true
  if netDiag and s.tick mod 60 == 0:
    clientDiagPending = true
  gs.timeLeft = s.timeLeft
  gs.score = int(s.score)
  gs.collected = int(s.collected)
  gs.needed = int(s.needed)
  gs.levelIndex = int(s.levelIndex)
  if s.phase <= uint8(ord(high(Phase))):
    gs.phase = Phase(s.phase)
  gs.exitOpen = (s.flags and NetStateFlagExitOpen) != 0
  gs.levelCompleted = (s.flags and NetStateFlagLevelCompleted) != 0
  gs.timeExpired = (s.flags and NetStateFlagTimeExpired) != 0

  for netHero in s.heroes:
    let index = int(netHero.index)
    if index >= 4:
      continue
    if not world.hasPlayerSlot(index) and
        (netHero.flags and NetHeroFlagDown) == 0:
      # A hero we have not seen yet: create it from the snapshot's slot
      # and character, then place it below.
      discard world.appendPlayer(index, int(netHero.character),
                                 int(netHero.lives))
    if index >= world.players.len:
      continue
    var hero = addr world.players[index]
    if (netHero.flags and NetHeroFlagDown) != 0 and
        int(netHero.lives) == 0:
      # Out of lives on the host: it has no hero object any more, so the
      # client must drop its own instead of leaving a ghost sprite.
      if hero.obj != nil and not world.isDestroyed(hero.obj):
        world.destroyObject(hero.obj)
        hero.obj = nil
      hero.down = true
      hero.lives = 0
      continue
    if hero.obj == nil:
      continue
    let authoritativeX = dequantise(netHero.x)
    let authoritativeY = dequantise(netHero.y)
    if index == session.slot and netPredictOn:
      reconcileLocalHero(hero, netHero, authoritativeX, authoritativeY)
    else:
      discard hero.obj.setWorldPosition(newVector(
        authoritativeX, authoritativeY, hero.obj.getWorldPosition().fZ))
      discard hero.obj.setSpeed(newVector(netHero.vx, netHero.vy, 0.0'f32))
    hero.lives = int(netHero.lives)
    if index < 4:
      gs.bombs[index] = int(netHero.bombs)
    hero.character = int(netHero.character)
    hero.down = (netHero.flags and NetHeroFlagDown) != 0
    # Facing: the predicted local hero sets its own from the live input
    # (predictStep), the others take it from the snapshot.
    if not (index == session.slot and netPredictOn):
      let wantFacing = if (netHero.flags and NetHeroFlagLeft) != 0: -1 else: 1
      if wantFacing != hero.facing and hero.obj != nil:
        hero.facing = wantFacing
        discard hero.obj.setFlip(wantFacing < 0, false)
    hero.invulnTimer = netHero.invulnTimer
    hero.respawnTimer = netHero.respawnTimer
    let wantAnim =
      case netHero.anim
      of 1'u8: "Run"
      of 2'u8: "Dig"
      else: "Idle"
    # The predicted local hero owns its own Run/Idle animation (predictStep
    # sets it from the live input, because the snapshot's value is a round
    # trip old and would make it flicker). The Dig swing is a host-side
    # event (it depends on what was dug, which the client does not simulate)
    # so take that from the snapshot.
    let localPredicted = index == session.slot and netPredictOn
    let localSwing = localPredicted and wantAnim == "Dig" and
      not hero.down
    if (localSwing or not localPredicted) and hero.currentAnim != wantAnim and
        not hero.down:
      hero.currentAnim = wantAnim
      let fullName =
        (if hero.character <= 0: wantAnim
         else: wantAnim & "P" & $(hero.character + 1))
      discard hero.obj.setCurrentAnim(fullName.cstring)

  reconcileBoulders(s)
  reconcileGems(s)
  reconcileBombs(s)
  reconcileCreatures(s)
  reconcileExit(s)
  if dumpBouldersDeferred:
    dumpBouldersDeferred = false
    dumpBoulders("client")
  gs.hudDirty = true

# ---------------------------------------------------------------------------
# Message dispatch
# ---------------------------------------------------------------------------

proc dropPeer(peer: ptr ENetPeer) =
  ## Host: a client left (Bye or disconnect). Frees its slot so the next
  ## joiner can take it; the hero it owned stays down (out of the run).
  ## A peer that never got a slot (rejected token, or a disconnect before
  ## Hello) just goes away without touching the party.
  if peer == nil:
    return
  var removed = false
  for slot, candidate in session.peers:
    if candidate == peer:
      session.peers.del(slot)
      session.terrainAcked.del(slot)
      gs.joined[slot] = false
      if slot < world.players.len and world.players[slot].obj != nil:
        world.players[slot].down = true
      gs.hudDirty = true
      removed = true
      break
  if removed and session.dedicated and session.peers.len == 0:
    # The party is over: a dedicated server goes back to waiting for the
    # next group with a fresh cave, a fresh token and no leftover damage.
    hostRoundResetRequested = true

proc handleControl(peer: ptr ENetPeer; data: string) =
  ## The grid may be larger than an ordinary control message (see
  ## NetMaxTerrainMessageSize), so allow it here and let the decoder
  ## validate the rest.
  if not data.withinLimit(NetMaxTerrainMessageSize):
    return
  case msgKind(data)
  of nmHello:
    if isHost():
      var wanted = ""
      let hellOk = decodeHello(data, wanted)
      if netDiag:
        echo "NETDIAG hello ok=", hellOk, " wanted=[", wanted, "] have=[",
             roomToken, "]"
      if not hellOk:
        sendControl(peer, encodeBye())
        return
      # Party token check. Empty token on the first join generates one;
      # after that every joiner must present it.
      if roomToken.len == 0 and not roomTokenSet:
        roomToken = generateRoomToken()
        roomTokenSet = true
        echo "Net: party token ", roomToken
      if wanted.len > 0 and wanted != roomToken:
        echo "Net: rejected join with wrong token"
        sendControl(peer, encodeBye())
        return
      # Assign the next free slot and welcome the client. A dedicated
      # server has no local hero, so slot 0 is available too.
      var slot = -1
      for candidate in (if session.dedicated: 0 else: 1) ..< NetMaxPeers:
        if not session.peers.hasKey(candidate):
          slot = candidate
          break
      if slot < 0:
        sendControl(peer, encodeBye())
        return
      session.peers[slot] = peer
      session.playerCount = max(session.playerCount, slot + 1)
      gs.joined[slot] = true
      gs.playerCount = session.playerCount
      if slot >= world.players.len:
        discard world.appendPlayer(slot, clamp(gs.character[slot], 0, 3),
                                   gs.runLives[slot], gs.runDown[slot])
      sendControl(peer, encodeWelcome(NetWelcome(
        slot: uint8(slot),
        playerCount: uint8(session.playerCount),
        levelIndex: uint8(clamp(gs.levelIndex, 0, 255)),
        levelCount: uint8(clamp(gs.levelCount, 0, 255)),
        lives: uint8(clamp(gs.runLives[slot], 0, 255)),
        diamondScore: uint16(clamp(gs.diamondScore, 0, 65535)),
        timeBonusPerSecond: uint16(clamp(gs.timeBonusPerSecond, 0, 65535)),
        room: roomToken)))
      # This peer has no terrain baseline yet: the diff pass sends it the
      # full grid on the next tick.
      session.terrainAcked[slot] = false
  of nmWelcome:
    if isClient():
      var welcome: NetWelcome
      if decodeWelcome(data, welcome):
        session.slot = int(welcome.slot)
        session.playerCount = int(welcome.playerCount)
        session.connected = true
        sessionFrames = 0'u32
        if welcome.room.len > 0:
          roomToken = welcome.room
          if clientRoom.len == 0:
            # We were the first to join: this is OUR party token, share it
            # out-of-band so the others can join the same party.
            session.pendingText.add("Party token: " & roomToken)
        # Match the host's cave before its terrain grid arrives: the grid
        # is applied against worldW/worldH.
        if int(welcome.levelIndex) != gs.levelIndex:
          gs.levelIndex = int(welcome.levelIndex)
          discard world.loadWorld(int(welcome.levelIndex))
        world.clearDynamicEntities()
        creatures.clearCreatures()
        resetClientEntities()
        gs.levelCount = int(welcome.levelCount)
        gs.diamondScore = int(welcome.diamondScore)
        gs.timeBonusPerSecond = int(welcome.timeBonusPerSecond)
        gs.playerCount = int(welcome.playerCount)
  of nmLevelStart:
    if isClient():
      var levelIndex, playerCount: uint8
      if decodeLevelStart(data, levelIndex, playerCount):
        resetClientEntities()
        gs.levelIndex = int(levelIndex)
        gs.playerCount = int(playerCount)
        discard world.loadWorld(int(levelIndex))
        creatures.spawnPending()
        gs.hudDirty = true
  of nmTerrain:
    if isClient():
      var grid: seq[uint32]
      var width, height: int
      if decodeTerrain(data, grid, width, height):
        # The host's grid is authoritative: load the same cave for its
        # geometry (worldW/worldH, spawns) and then replace the dynamic
        # entities with the host's from the snapshots that follow.
        discard world.applyTerrainGrid(grid, width, height)
        world.clearDynamicEntities()
        resetClientEntities()
        creatures.clearCreatures()
        gs.hudDirty = true
  of nmTerrainDiff:
    if isClient():
      var changes: seq[NetCellChange]
      if decodeTerrainDiff(data, changes):
        inc session.terrainDiffs
        for change in changes:
          let index = int(change.index)
          if index < world.worldW * world.worldH:
            world.applyTerrainCell(index mod world.worldW,
                                   index div world.worldW, change.code)
        gs.hudDirty = true
  of nmFx:
    if isClient():
      var code: uint8
      var x, y: int16
      var count: uint8
      if decodeFx(data, code, x, y, count):
        let config = fxConfig(code)
        if config != "" and count > 0:
          inc session.fxReceived
          world.spawnBurstLocal(config,
            newVector(dequantise(x), dequantise(y), 0.0'f32), int(count))
  of nmEvent:
    if isClient():
      var text: string
      var duration: float32
      if decodeEvent(data, text, duration):
        session.pendingText.add(text)
  of nmBye:
    if isClient():
      # The host is leaving: the session is over for us too.
      session.error = "host closed the session"
      stop()
    elif isHost():
      # One client left on its own: drop that peer's slot, keep hosting.
      dropPeer(peer)
  else:
    discard

proc processStateData(data: string) =
  ## Decode and apply one snapshot (already past any simulated latency).
  var state: NetState
  if decodeState(data, state):
    session.lastSnapshotSize = data.len
    if state.tick >= session.lastStateTick:
      applyState(state)

proc processInputData(peer: ptr ENetPeer; data: string) =
  ## Decode and apply one client input line.
  var seqNo: uint32
  var dx, dy: float32
  if not decodeInput(data, seqNo, dx, dy):
    return
  # Which slot does this peer play?
  for slot, candidate in session.peers:
    if candidate == peer:
      applyInput(slot, dx, dy)
      # Echo the sequence back in the snapshot so the client knows which of
      # its inputs the host has consumed (client-side prediction).
      session.appliedInputSeq[slot] = seqNo
      return

proc handleState(peer: ptr ENetPeer; data: string) =
  if not isClient() or not data.withinLimit(NetMaxMessageSize):
    return
  if msgKind(data) != nmState:
    return
  if netLagTicks > 0:
    delayedStates.add((lagClock + netLagTicks.uint32, data))
    return
  processStateData(data)

proc handleInput(peer: ptr ENetPeer; data: string) =
  if not isHost() or not data.withinLimit(NetMaxMessageSize):
    return
  if msgKind(data) != nmInput:
    return
  if netLagTicks > 0:
    delayedInputs.add((lagClock + netLagTicks.uint32, data, peer))
    return
  processInputData(peer, data)

proc pollEvents*(deltaTime: float32) =
  ## Drains ENet once per frame. Called from updateGame before the game
  ## logic so this tick sees the newest snapshots/inputs.
  if session.host == nil:
    return
  session.connectStarted += deltaTime
  inc sessionFrames
  if netLagTicks > 0:
    # Release messages whose simulated latency has elapsed.
    inc lagClock
    let now = lagClock
    var i = 0
    while i < delayedStates.len:
      if delayedStates[i].dueTick <= now:
        processStateData(delayedStates[i].data)
        delayedStates.delete(i)
      else:
        inc i
    var j = 0
    while j < delayedInputs.len:
      if delayedInputs[j].dueTick <= now:
        processInputData(delayedInputs[j].peer, delayedInputs[j].data)
        delayedInputs.delete(j)
      else:
        inc j
  var event: NetEvent
  while session.host.poll(event, 0):
    case event.kind
    of eeConnect:
      if isClient():
        session.connected = true
        discard session.peer.send(encodeHello(clientRoom), channel = ControlChannel,
                                  reliable = true)
      elif isHost():
        discard # slot assignment happens on Hello
    of eeReceive:
      # Route by message kind, not by channel: both directions share the
      # unreliable channel (client input up, host snapshots down), so the
      # channel alone cannot tell them apart.
      if msgKind(event.data) == nmState:
        handleState(event.peer, event.data)
      elif msgKind(event.data) == nmInput:
        handleInput(event.peer, event.data)
      else:
        handleControl(event.peer, event.data)
    of eeDisconnect:
      if isClient():
        session.error = "disconnected from host"
        stop()
      elif isHost():
        dropPeer(event.peer)
    of eeNone:
      discard
  # Reliable control traffic is flushed at the end of the frame.
  if isClient() and not session.connected and
      session.connectStarted > NetConnectTimeoutMs.float32 / 1000.0'f32:
    session.error = "connection timed out"
    stop()

# ---------------------------------------------------------------------------
# Per-tick driver
# ---------------------------------------------------------------------------

proc hostLevelChanged*() =
  ## Host: the cave was (re)loaded - tell every client which cave and give
  ## them its full terrain grid again. Called by rockrun's reloadLevel /
  ## startRun / completeLevel paths.
  if not isHost() or session.host == nil:
    return
  broadcastControl(encodeLevelStart(uint8(clamp(gs.levelIndex, 0, 255)),
                                    uint8(clamp(session.playerCount, 1, 4))))
  resetTerrainSync()

proc broadcastState*(s: NetState) =
  ## Host: sends one snapshot to every joined client on the unreliable
  ## channel. Called once per simulated tick.
  if not isHost() or session.host == nil:
    return
  let data = encodeState(s)
  session.lastSnapshotSize = data.len
  forgetDeadIds(boulderIds)
  forgetDeadIds(gemIds)
  forgetDeadIds(creatureIds)
  forgetDeadIds(bombIds)
  if dumpTick != 0 and session.tick == dumpTick:
    dumpGrid("host")
  if netDiag and session.tick mod 60 == 0:
    echo "NETDIAG host tick=", session.tick, " bytes=", data.len,
         " peers=", session.peers.len, " heroes=", s.heroes.len,
         " boulders=", s.boulders.len, " sand=", world.sandCellCount(),
         " grains=", world.totalGrainCount(),
         " thash=", world.terrainHash(),
         " maxAngle=", world.maxBoulderAngle(),
         " heroLives=", heroLives(),
         " fxSent=", session.fxSent
  for _, peer in session.peers:
    sendState(peer, data)
    inc session.snapshotsSent
  sendTerrainDiffs()
  flushFx()

proc predictStep(dx, dy: float32; deltaTime: float32) =
  ## Advance the local hero by one fixed step of its own input. Deliberately
  ## the same simple integration movement.nim applies to an unblocked hero
  ## (absolute velocity, no gravity) - the host's physics still decides
  ## what really happens (boulders, pushes, gems); this is the dead-reckoning
  ## that hides the round trip.
  ##
  ## Two things it must not do: walk into a brick/steel/amoeba cell (the
  ## host's lattice would stop the hero there and the client would snap a
  ## round trip later), or step a different length than the host's tick.
  if world.players.len == 0 or session.slot >= world.players.len:
    return
  let hero = addr world.players[session.slot]
  if hero.obj == nil or hero.down or hero.respawnTimer > 0.0:
    return
  if dx != 0.0'f32:
    let want = if dx < 0.0'f32: -1 else: 1
    if want != hero.facing:
      hero.facing = want
      discard hero.obj.setFlip(want < 0, false)
  if dx == 0.0'f32 and dy == 0.0'f32:
    predictAccum = 0.0'f32
    if hero.currentAnim != "Idle":
      hero.currentAnim = "Idle"
      let idleName =
        (if hero.character <= 0: "Idle" else: "IdleP" & $(hero.character + 1))
      discard hero.obj.setCurrentAnim(idleName.cstring)
    return
  predictAccum += deltaTime
  const Step = 1.0'f32 / NetTickRate
  # Cap the catch-up so a long frame cannot teleport the hero.
  var steps = 0
  while predictAccum >= Step and steps < 4:
    predictAccum -= Step
    inc steps
    let position = hero.obj.getWorldPosition()
    let stepX = dx * PlayerSpeed * Step
    let stepY = dy * PlayerSpeed * Step
    let targetX = position.fX + stepX
    let targetY = position.fY + stepY
    let (cx, cy) = world.cellOf(newVector(targetX, targetY, position.fZ))
    if world.heroCellBlocked(cx, cy):
      # A wall: the host would not move the hero either. Do not accumulate
      # drift into it - stop predicting and let the snapshot confirm.
      predictAccum = 0.0'f32
      break
    discard hero.obj.setWorldPosition(newVector(targetX, targetY,
                                                position.fZ))
    discard hero.obj.setSpeed(newVector(dx * PlayerSpeed, dy * PlayerSpeed,
                                        0.0'f32))
  # Run/idle animation is driven here as well: the snapshot's animation is
  # a round trip old, so without this the client's own hero looks frozen
  # until the host's answer arrives.
  hero.currentAnim = "Run"
  let fullName =
    (if hero.character <= 0: "Run" else: "RunP" & $(hero.character + 1))
  discard hero.obj.setCurrentAnim(fullName.cstring)

proc captureLocalInput*(dx, dy: float32; deltaTime: float32 = 1.0'f32 / 60.0'f32) =
  ## Client: sends this tick's input to the host (unreliable) and applies it
  ## to the local hero right away so movement never waits for the round
  ## trip. The input is remembered until the host acknowledges it.
  ##
  ## Only while the cave is actually being played: sending (and predicting)
  ## movement during the intro, the countdown, a pause or the level-complete
  ## screen used to nudge the local hero around while the host's hero stood
  ## still - a guaranteed snap when play resumed.
  if not isClient() or session.peer == nil or not session.connected:
    return
  if gs.phase != phPlaying:
    predictAccum = 0.0'f32
    return
  inc session.lastInputSeq
  if session.peer.send(encodeInput(session.lastInputSeq, dx, dy),
                       channel = StateChannel, reliable = false):
    inc session.inputsSent
  pendingInputs.add(PredictedInput(seqNo: session.lastInputSeq, dx: dx,
                                   dy: dy))
  if pendingInputs.len > NetPredictionHistory:
    pendingInputs.delete(0)
  if netPredictOn:
    predictStep(dx, dy, deltaTime)

proc hostFlush*() =
  ## Host: pushes queued reliable control packets out.
  if session.host != nil:
    session.host.flush()

proc clientFlush*() =
  ## Client: pushes queued packets out, then prints the tick's diagnostic.
  if session.host != nil:
    session.host.flush()
  if dumpPending:
    dumpPending = false
    dumpGrid("client", withBoulders = false)
  emitClientDiag()

proc sessionSummary*(): string =
  ## One-line state for the startup test / diagnostics.
  case session.role
  of nrOff: "off"
  of nrHost:
    "host slot=" & $session.slot & " peers=" & $session.peers.len &
      " sent=" & $session.snapshotsSent
  of nrClient:
    "client slot=" & $session.slot & " connected=" & $session.connected &
      " snapshots=" & $session.snapshotsReceived &
      " inputs=" & $session.inputsSent

# ---------------------------------------------------------------------------
# Startup test support: a headless handshake over loopback
# ---------------------------------------------------------------------------

proc runNetSelfTest*(port: uint16): tuple[ok: bool; message: string] =
  ## Two-host loopback smoke test used by the scripted startup test: a
  ## temporary host and client exchange Hello/Welcome on the real
  ## protocol, so a regression in the wire format or the ENet wiring
  ## fails the normal test run. The live session is untouched.
  var probeHost: NetHost
  var probeClient: NetHost
  try:
    enetInit()
    probeHost = newEnetServer(port, maxPeers = 2, channels = 2)
    probeClient = newEnetClient(channels = 2)
  except NetError as e:
    enetShutdown()
    return (false, "could not create probe hosts: " & e.msg)

  defer:
    if probeClient != nil:
      probeClient.close()
    if probeHost != nil:
      probeHost.close()
    enetShutdown()

  let connectPeer = probeClient.connect("127.0.0.1", port, channels = 2)
  var clientPeer: ptr ENetPeer = nil
  var welcomed = false
  var slot = -1

  for _ in 0 ..< 300:
    var event: NetEvent
    while probeHost.poll(event, 0):
      case event.kind
      of eeConnect:
        discard
      of eeReceive:
        if msgKind(event.data) == nmHello and decodeHello(event.data):
          slot = 1
          discard event.peer.send(encodeWelcome(NetWelcome(slot: 1,
            playerCount: 2, levelIndex: 0, levelCount: 5, lives: 3,
            diamondScore: 100, timeBonusPerSecond: 5)),
            channel = ControlChannel, reliable = true)
          probeHost.flush()
      else:
        discard
    while probeClient.poll(event, 0):
      case event.kind
      of eeConnect:
        if event.peer == connectPeer:
          clientPeer = event.peer
          discard clientPeer.send(encodeHello(), channel = ControlChannel,
                                  reliable = true)
          probeClient.flush()
      of eeReceive:
        var welcome: NetWelcome
        if msgKind(event.data) == nmWelcome and
            decodeWelcome(event.data, welcome):
          welcomed = welcome.slot == 1 and welcome.playerCount == 2
      else:
        discard
    if welcomed and slot == 1:
      break
    sleep(2)

  if not welcomed and clientPeer != nil:
    # One more attempt in case the Hello raced the connect event.
    discard clientPeer.send(encodeHello(), channel = ControlChannel,
                            reliable = true)
    probeClient.flush()
    for _ in 0 ..< 100:
      var event: NetEvent
      while probeHost.poll(event, 0):
        if event.kind == eeReceive and msgKind(event.data) == nmHello:
          discard event.peer.send(encodeWelcome(NetWelcome(slot: 1,
            playerCount: 2, levelIndex: 0, levelCount: 5, lives: 3,
            diamondScore: 100, timeBonusPerSecond: 5)),
            channel = ControlChannel, reliable = true)
          probeHost.flush()
      while probeClient.poll(event, 0):
        var welcome: NetWelcome
        if event.kind == eeReceive and msgKind(event.data) == nmWelcome and
            decodeWelcome(event.data, welcome):
          welcomed = welcome.slot == 1
      if welcomed:
        break
      sleep(2)

  if welcomed:
    result = (true, "handshake ok")
  else:
    result = (false, "handshake failed")
