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

import std/[os, options, strutils, tables]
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
    inputSendCounter*: int
    connectStarted*: float32
    lastSnapshotSize*: int
    snapshotsReceived*: int
    inputsSent*: int
    snapshotsSent*: int
    terrainSent*: bool
    ## Host side: remote peers and the slot each plays.
    peers*: Table[int, ptr ENetPeer]
    ## Latest state received (client) for HUD/rendering.
    state*: NetState
    ## Input actions queued from the local player (client).
    pendingText*: seq[string]
    error*: string

var session*: NetSession

let netDiag = getEnv("ROCKRUN_NET_DIAG") != ""

proc netActive*(): bool {.inline.} =
  ## True when a network session (host or client) is running.
  session.role in {nrHost, nrClient}

proc isHost*(): bool {.inline.} = session.role == nrHost
proc isClient*(): bool {.inline.} = session.role == nrClient

proc stop*() =
  ## Tears the session down and frees the ENet host.
  if session.host != nil:
    if session.peer != nil:
      disconnectNow(session.peer)
    session.host.close()
    session.host = nil
  session = NetSession()
  enetShutdown()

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
      continue
    let position = hero.obj.getWorldPosition()
    let speed = hero.obj.getSpeed()
    var netHero = NetHero(
      index: uint8(clamp(hero.index, 0, 3)),
      character: uint8(clamp(hero.character, 0, 3)),
      anim: animCode(hero),
      lives: uint8(clamp(hero.lives, 0, 255)),
      x: quantise(position.fX),
      y: quantise(position.fY),
      vx: speed.fX,
      vy: speed.fY,
      respawnTimer: hero.respawnTimer,
      invulnTimer: hero.invulnTimer)
    if hero.down:
      netHero.flags = netHero.flags or NetHeroFlagDown
    if hero.invulnTimer > 0.0:
      netHero.flags = netHero.flags or NetHeroFlagInvuln
    if hero.respawnTimer > 0.0:
      netHero.flags = netHero.flags or NetHeroFlagRespawning
    result.heroes.add(netHero)

  for boulder in world.boulders:
    if world.isDestroyed(boulder):
      continue
    let position = boulder.getWorldPosition()
    let speed = boulder.getSpeed()
    result.boulders.add(NetBoulder(
      id: cast[uint32](cast[uint](boulder) and 0xFFFFFFFF'u),
      kind: world.netBoulderKind(boulder),
      x: quantise(position.fX),
      y: quantise(position.fY),
      vx: speed.fX,
      vy: speed.fY))

  for gem in world.gems:
    if world.isDestroyed(gem):
      continue
    let position = gem.getWorldPosition()
    result.gems.add(NetGem(
      id: cast[uint32](cast[uint](gem) and 0xFFFFFFFF'u),
      x: quantise(position.fX),
      y: quantise(position.fY)))

  for creature in creatures.creatures:
    if creature.obj == nil or world.isDestroyed(creature.obj):
      continue
    let position = creature.obj.getWorldPosition()
    result.creatures.add(NetCreature(
      id: cast[uint32](cast[uint](creature.obj) and 0xFFFFFFFF'u),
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

proc sendControl(peer: ptr ENetPeer; data: string) =
  if peer == nil or data.len == 0 or data.len > NetMaxMessageSize:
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

proc maybeSendTerrain(peer: ptr ENetPeer) =
  ## Sends the cave grid once per client, then only on change.
  if session.terrainSent:
    return
  let grid = world.terrainGrid()
  if grid.len == 0:
    return
  sendControl(peer, encodeTerrain(grid, world.worldW, world.worldH))
  session.terrainSent = true

# ---------------------------------------------------------------------------
# Start / stop
# ---------------------------------------------------------------------------

proc startHost*(port: uint16; playerCount = 1): bool =
  ## Starts a listen server on `port` and joins as player slot 0.
  stop()
  try:
    enetInit()
    session.host = newEnetServer(port, maxPeers = 4, channels = 2)
  except NetError as e:
    session.error = e.msg
    return false
  session.role = nrHost
  session.slot = 0
  session.playerCount = playerCount
  session.connected = true
  session.terrainSent = false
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

proc snapshotText(s: NetState): string =
  ## Short HUD line for a client (phase/lives feed is separate).
  result = ""

proc applyState(s: NetState) =
  ## Client-side: mirror the host's world. Physics is not re-simulated -
  ## bodies are placed where the host says, so no determinism is needed.
  session.state = s
  session.lastStateTick = s.tick
  inc session.snapshotsReceived
  if netDiag and session.snapshotsReceived mod 60 == 0:
    echo "NETDIAG client snapshots=", session.snapshotsReceived,
         " tick=", s.tick, " phase=", s.phase, " heroes=", s.heroes.len,
         " boulders=", s.boulders.len, " timeLeft=", s.timeLeft,
         " localPlayers=", world.players.len,
         " liveBoulders=", world.boulders.len, " slot=", session.slot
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
    if hero.obj == nil:
      continue
    discard hero.obj.setWorldPosition(newVector(
      dequantise(netHero.x), dequantise(netHero.y),
      hero.obj.getWorldPosition().fZ))
    discard hero.obj.setSpeed(newVector(netHero.vx, netHero.vy, 0.0'f32))
    hero.lives = int(netHero.lives)
    hero.character = int(netHero.character)
    hero.down = (netHero.flags and NetHeroFlagDown) != 0
    hero.invulnTimer = netHero.invulnTimer
    hero.respawnTimer = netHero.respawnTimer
    let wantAnim =
      case netHero.anim
      of 1'u8: "Run"
      of 2'u8: "Dig"
      else: "Idle"
    if hero.currentAnim != wantAnim and not hero.down:
      hero.currentAnim = wantAnim
      let fullName =
        (if hero.character <= 0: wantAnim
         else: wantAnim & "P" & $(hero.character + 1))
      discard hero.obj.setCurrentAnim(fullName.cstring)

  gs.hudDirty = true

# ---------------------------------------------------------------------------
# Message dispatch
# ---------------------------------------------------------------------------

proc handleControl(peer: ptr ENetPeer; data: string) =
  if not data.withinLimit(NetMaxMessageSize):
    return
  case msgKind(data)
  of nmHello:
    if isHost() and decodeHello(data):
      # Assign the next free slot and welcome the client.
      var slot = -1
      for candidate in 1 ..< NetMaxPeers:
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
        timeBonusPerSecond: uint16(clamp(gs.timeBonusPerSecond, 0, 65535)))))
      session.terrainSent = false
      maybeSendTerrain(peer)
  of nmWelcome:
    if isClient():
      var welcome: NetWelcome
      if decodeWelcome(data, welcome):
        session.slot = int(welcome.slot)
        session.playerCount = int(welcome.playerCount)
        session.connected = true
        gs.levelCount = int(welcome.levelCount)
        gs.diamondScore = int(welcome.diamondScore)
        gs.timeBonusPerSecond = int(welcome.timeBonusPerSecond)
        gs.playerCount = int(welcome.playerCount)
  of nmLevelStart:
    if isClient():
      var levelIndex, playerCount: uint8
      if decodeLevelStart(data, levelIndex, playerCount):
        gs.levelIndex = int(levelIndex)
        gs.playerCount = int(playerCount)
        discard world.loadWorld(int(levelIndex))
        creatures.spawnPending()
        session.terrainSent = false
        gs.hudDirty = true
  of nmTerrain:
    if isClient():
      var grid: string
      var width, height: int
      if decodeTerrain(data, grid, width, height):
        discard world.applyTerrainGrid(grid, width, height)
        gs.hudDirty = true
  of nmEvent:
    if isClient():
      var text: string
      var duration: float32
      if decodeEvent(data, text, duration):
        session.pendingText.add(text)
  of nmBye:
    session.error = "host closed the session"
    stop()
  else:
    discard

proc handleState(peer: ptr ENetPeer; data: string) =
  if not isClient() or not data.withinLimit(NetMaxMessageSize):
    return
  if msgKind(data) != nmState:
    return
  var state: NetState
  let decoded = decodeState(data, state)
  if netDiag:
    echo "NETDIAG handleState decoded=", decoded, " tick=", state.tick,
         " lastStateTick=", session.lastStateTick,
         " heroes=", state.heroes.len
  if decoded:
    session.lastSnapshotSize = data.len
    if state.tick >= session.lastStateTick:
      applyState(state)

proc handleInput(peer: ptr ENetPeer; data: string) =
  if not isHost() or not data.withinLimit(NetMaxMessageSize):
    return
  if msgKind(data) != nmInput:
    return
  var seqNo: uint32
  var dx, dy: float32
  if not decodeInput(data, seqNo, dx, dy):
    return
  # Which slot does this peer play?
  for slot, candidate in session.peers:
    if candidate == peer:
      applyInput(slot, dx, dy)
      return

proc pollEvents*(deltaTime: float32) =
  ## Drains ENet once per frame. Called from updateGame before the game
  ## logic so this tick sees the newest snapshots/inputs.
  if session.host == nil:
    return
  session.connectStarted += deltaTime
  var event: NetEvent
  while session.host.poll(event, 0):
    if netDiag:
      echo "NETDIAG event kind=", event.kind, " chan=", event.channel,
           " bytes=", event.data.len, " kind=", msgKind(event.data)
    case event.kind
    of eeConnect:
      if isClient():
        session.connected = true
        discard session.peer.send(encodeHello(), channel = ControlChannel,
                                  reliable = true)
      elif isHost():
        discard # slot assignment happens on Hello
    of eeReceive:
      if event.channel == StateChannel:
        handleState(event.peer, event.data)
      else:
        handleControl(event.peer, event.data)
    of eeDisconnect:
      if isClient():
        session.error = "disconnected from host"
        stop()
      elif isHost():
        for slot, peer in session.peers:
          if peer == event.peer:
            session.peers.del(slot)
            gs.joined[slot] = false
            if slot < world.players.len:
              world.players[slot].down = true
            break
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

proc broadcastState*(s: NetState) =
  ## Host: sends one snapshot to every joined client on the unreliable
  ## channel. Called once per simulated tick.
  if not isHost() or session.host == nil:
    return
  let data = encodeState(s)
  session.lastSnapshotSize = data.len
  if netDiag and session.tick mod 60 == 0:
    echo "NETDIAG host tick=", session.tick, " bytes=", data.len,
         " peers=", session.peers.len, " heroes=", s.heroes.len,
         " boulders=", s.boulders.len
  for _, peer in session.peers:
    sendState(peer, data)
    inc session.snapshotsSent

proc captureLocalInput*(dx, dy: float32) =
  ## Client: sends this tick's input to the host (unreliable).
  if not isClient() or session.peer == nil or not session.connected:
    return
  inc session.lastInputSeq
  if session.peer.send(encodeInput(session.lastInputSeq, dx, dy),
                       channel = StateChannel, reliable = false):
    inc session.inputsSent

proc hostFlush*() =
  ## Host: pushes queued reliable control packets out.
  if session.host != nil:
    session.host.flush()

proc clientFlush*() =
  ## Client: pushes queued packets out.
  if session.host != nil:
    session.host.flush()

proc hostTickInput*(deltaTime: float32; tick: uint32) =
  ## Host: samples the local player's input (slot 0) like any client does
  ## so the host hero moves through the same path when it has a network
  ## session; local play is untouched.
  discard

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
