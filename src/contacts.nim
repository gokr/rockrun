## Physics contact handling for Rockrun.
##
## ORX dispatches physics contact events while Box2D is stepping; bodies
## must not be destroyed from inside those callbacks, so contacts are only
## recorded here and drained later once per frame.
import strutils
import strformat
import tables
import norx
import game
import world
import creatures
import ui

type
  Contact = object
    first: ptr orxOBJECT
    second: ptr orxOBJECT
    position: orxVECTOR
    normal: orxVECTOR

  ObjKind = enum
    kOther
    kPlayer
    kBoulder
    kDiamond
    kBomb
    kDirt
    kWall
    kExit
    kCreature

var
  pendingContacts: seq[Contact]
  speedBeforeStep: Table[pointer, tuple[x, y: float32]]
  ## Speeds sampled just before each physics step. Contact events fire
  ## inside Box2D's step and are drained the next frame, by which time the
  ## solver has already zeroed a landing body's velocity: without this
  ## snapshot every landing looks like a gentle settle and no thud plays.

proc physicsEventHandler(event: ptr orxEVENT): orxSTATUS {.cdecl.} =
  ## Queues contact events without touching any bodies.
  if event.eID != ord(PHYSICS_EVENT_CONTACT_ADD):
    return STATUS_SUCCESS
  when defined(debugContacts):
    if cast[ptr orxOBJECT](event.hRecipient) != nil and
        cast[ptr orxOBJECT](event.hSender) != nil:
      echo "CONTACT_ADD ", objectKind(cast[ptr orxOBJECT](event.hRecipient)),
           " vs ", objectKind(cast[ptr orxOBJECT](event.hSender))
  let
    recipient = cast[ptr orxOBJECT](event.hRecipient)
    sender = cast[ptr orxOBJECT](event.hSender)
  if recipient == nil or sender == nil:
    return STATUS_SUCCESS
  var contact = Contact(first: recipient, second: sender)
  if event.pstPayload != nil:
    let payload = cast[ptr orxPHYSICS_EVENT_PAYLOAD](event.pstPayload)
    contact.position = payload.vPosition
    contact.normal = payload.vNormal
  pendingContacts.add(contact)
  result = STATUS_SUCCESS

proc registerContactHandler*(): orxSTATUS =
  addHandler(EVENT_TYPE_PHYSICS, physicsEventHandler)

proc unregisterContactHandler*(): orxSTATUS =
  removeHandler(EVENT_TYPE_PHYSICS, physicsEventHandler)

proc kindOf(gameObject: ptr orxOBJECT): ObjKind =
  let name = objectKind(gameObject)
  if name.startsWith("Sand"): kDirt
  elif name.startsWith("Boulder"): kBoulder
  elif name == "Firefly" or name == "Butterfly": kCreature
  else:
    case name
    of "Player", "Player2", "Player3", "Player4": kPlayer
    of "Diamond": kDiamond
    of "Bomb Pickup": kBomb
    of "Wall": kWall
    of "Exit": kExit
    else: kOther

proc pick(firstKind, secondKind: ObjKind; wanted: ObjKind;
          first, second: ptr orxOBJECT): ptr orxOBJECT =
  ## The object of the wanted kind, whichever side of the pair it is on.
  if firstKind == wanted: first else: second

proc sampledSpeed(gameObject: ptr orxOBJECT): tuple[x, y: float32] =
  ## Speed of the object before the step that produced the pending contact
  ## (falls back to the live speed when there is no sample).
  let key = cast[pointer](gameObject)
  if key in speedBeforeStep:
    return speedBeforeStep[key]
  let speed = gameObject.getSpeed()
  (speed.fX, speed.fY)

proc impactSpeed(gameObject: ptr orxOBJECT): float32 =
  let speed = sampledSpeed(gameObject)
  result = abs(speed.x) + abs(speed.y)

proc snapshotSpeeds*() =
  ## Records the speed of every dynamic object that can produce an impact
  ## sound. Call once per frame BEFORE the physics step runs (at the end
  ## of updateGame, which is registered at NORMAL priority; the physics
  ## plugin steps at LOWER priority later in the same tick).
  speedBeforeStep.clear()
  for boulder in world.boulders:
    if not world.isDestroyed(boulder):
      let speed = boulder.getSpeed()
      speedBeforeStep[cast[pointer](boulder)] = (speed.fX, speed.fY)
  for gem in world.gems:
    if not world.isDestroyed(gem):
      let speed = gem.getSpeed()
      speedBeforeStep[cast[pointer](gem)] = (speed.fX, speed.fY)
  # Heroes too: the crush rule compares the boulder's speed against the
  # hero's, and that hero speed has to be the pre-step one as well.
  for hero in world.players:
    if hero.obj != nil and not world.isDestroyed(hero.obj):
      let speed = hero.obj.getSpeed()
      speedBeforeStep[cast[pointer](hero.obj)] = (speed.fX, speed.fY)

proc killHero(heroObj: ptr orxOBJECT; reason: string) =
  ## Applies a death to the hero touching `heroObj` and plays the death
  ## feedback: red viewport flash, center message with the cause and the
  ## remaining lives.
  let index = world.playerOf(heroObj)
  if world.killPlayer(index, reason):
    gs.deathFlash = DeathFlashTime
    ui.showMessage((&"P{index + 1} {reason}").toUpperAscii(), 1.6)
    if index < world.players.len:
      let hero = world.players[index]
      ui.showSubMessage(
        (if hero.down: "OUT OF LIVES" else: &"LIVES {hero.lives}"), 1.6)

proc boulderApproach(boulder, other: ptr orxOBJECT;
                     normal: orxVECTOR):
    tuple[toward, closing, ny, boulderVy: float32] =
  ## The boulder's motion relative to `other` along the contact normal
  ## (re-oriented from the other body toward the boulder): `toward` is
  ## the boulder's own velocity component toward the body (negative =
  ## approaching), `closing` the speed at which the gap shrinks, `ny`
  ## the vertical component of the re-oriented normal (+y is DOWN in
  ## Rockrun, so a boulder above `other` has ny < 0).
  var n = normal
  let boulderPos = boulder.getWorldPosition()
  let otherPos = other.getWorldPosition()
  if n.fX * (boulderPos.fX - otherPos.fX) +
      n.fY * (boulderPos.fY - otherPos.fY) < 0.0:
    n.fX = -n.fX
    n.fY = -n.fY
  # Speeds from BEFORE the physics step that produced this contact: the
  # contact is drained a frame later, and by then Box2D's solver has
  # already zeroed a landing body's velocity. Reading the live speed made
  # every real landing look like a gentle settle, so the crush never
  # fired ("invincible hero") - and it made the outcome depend on how the
  # frames happened to line up, which is why it showed up in netplay.
  let bspeed = sampledSpeed(boulder)
  let ospeed = sampledSpeed(other)
  result.toward = bspeed.x * n.fX + bspeed.y * n.fY
  result.closing = (ospeed.x - bspeed.x) * n.fX +
                   (ospeed.y - bspeed.y) * n.fY
  result.ny = n.fY
  result.boulderVy = bspeed.y

proc heroCrush(boulder, hero: ptr orxOBJECT; normal: orxVECTOR): bool =
  ## Crush decision for heroes. Only a boulder coming DOWN onto the hero
  ## can crush (classic Boulder Dash): a boulder shoved or rolling into
  ## the hero from the side merely pushes. That orientation gate is the
  ## fix for the huge boulder killing on a sideways touch - the weight
  ## rule used to fire for any approach direction, so nudging the
  ## largest boulder killed the hero who touched it.
  ##
  ## Given a landing from above: a boulder can be HELD when it settles
  ## slowly (closing below HoldCrushSpeed, e.g. dug out from underneath)
  ## and the decision is by weight - pebbles and classic boulders are
  ## supported, only the largest crushes. Fast arrivals are impacts and
  ## judged by momentum (mass x closing).
  let motion = boulderApproach(boulder, hero, normal)
  if motion.toward >= 0.0 or motion.closing <= 0.0:
    return false
  # +y points down: boulder above the hero (ny < -0.5) and falling
  # (pre-step speed.fY > 0), or the hero pushing up into a descending
  # boulder.
  let fromAbove = motion.ny < -0.5'f32 and motion.boulderVy >= -1.0'f32
  if not fromAbove:
    return false
  let mass = boulder.getMass()
  if mass > HoldMass:
    return true
  result = motion.closing > HoldCrushSpeed and
           mass * motion.closing > CrushMomentum

proc heroCrushTest*(boulder, hero: ptr orxOBJECT; normal: orxVECTOR): bool =
  ## Exposes the crush predicate for the startup config check (deterministic
  ## rule test without relying on cave terrain/physics timing).
  heroCrush(boulder, hero, normal)

proc boulderImpactSound(boulder: ptr orxOBJECT): string =
  ## Big and huge boulders get the deeper, longer impact sample; pebbles
  ## and classic boulders cycle through three medium thud variations so
  ## frequent rocks do not repeat the same sample.
  if boulder.getMass() > 1.5'f32: "HeavyLandSound"
  else:
    case gs.thudCount mod 3
    of 0: "LandSound"
    of 1: "LandSound2"
    else: "LandSound3"

proc processContact(contact: Contact) =
  if gs.phase != phPlaying:
    return
  if world.isDestroyed(contact.first) or world.isDestroyed(contact.second):
    # Either body has meanwhile been destroyed (e.g. by digging); touches
    # to it are stale and must be ignored.
    return
  let
    firstKind = kindOf(contact.first)
    secondKind = kindOf(contact.second)
    pair = {firstKind, secondKind}

  if pair == {kPlayer, kDirt}:
    digSand(pick(firstKind, secondKind, kDirt, contact.first, contact.second),
            pick(firstKind, secondKind, kPlayer, contact.first, contact.second))

  elif pair == {kPlayer, kBomb}:
    # A bomb is picked up like a gem but does not count toward the quota.
    let bombObj = pick(firstKind, secondKind, kBomb,
                       contact.first, contact.second)
    let heroObj = pick(firstKind, secondKind, kPlayer,
                       contact.first, contact.second)
    collectBomb(bombObj, heroObj)

  elif pair == {kPlayer, kDiamond}:
    when defined(debugContacts):
      let gem = pick(firstKind, secondKind, kDiamond,
                     contact.first, contact.second)
      echo "PAIR player-diamond at ",
        gem.getWorldPosition().fX, ", ", gem.getWorldPosition().fY
    collectGem(pick(firstKind, secondKind, kDiamond,
                    contact.first, contact.second),
               pick(firstKind, secondKind, kPlayer,
                    contact.first, contact.second))

  elif pair == {kPlayer, kExit}:
    if gs.exitOpen:
      gs.levelCompleted = true
    else:
      ui.showSubMessage("Need " & $gemsLeft() & " more diamonds", 1.5)

  elif pair == {kBoulder, kPlayer}:
    let
      boulder = pick(firstKind, secondKind, kBoulder,
                     contact.first, contact.second)
      heroObj = pick(firstKind, secondKind, kPlayer,
                     contact.first, contact.second)
    if heroCrush(boulder, heroObj, contact.normal):
      killHero(heroObj, "Crushed by a boulder")
    elif impactSpeed(boulder) > ThudMinSpeed and
        gs.worldClockTime - gs.lastThud >= ThudInterval:
      gs.lastThud = gs.worldClockTime
      gs.thudCount += 1
      spawnBurst("DustPuff", contact.position, 2)
      world.playSound(boulder, "LandSound")

  elif pair == {kPlayer, kCreature}:
    let
      creatureObj = pick(firstKind, secondKind, kCreature,
                         contact.first, contact.second)
      heroObj = pick(firstKind, secondKind, kPlayer,
                     contact.first, contact.second)
    if not creatures.isDazed(creatureObj):
      # Dazed creatures (just dug out of their hiding wall) give the
      # player a reaction beat instead of killing instantly.
      killHero(heroObj,
        (if objectKind(creatureObj) == "Firefly": "Devoured by a firefly"
         else: "Caught by a butterfly"))

  elif pair == {kCreature, kDirt}:
    # Pressed against sand: keeps the wake-up daze alive so digging the
    # wall away never grants an instant kill.
    creatures.markTouchingSand(pick(firstKind, secondKind, kCreature,
                                    contact.first, contact.second))

  elif pair == {kBoulder, kCreature}:
    ## Crushing is decided once per frame in creatures.crushCreaturesByBoulders()
    ## (contacts only fire when two bodies first touch, so a boulder resting
    ## against a creature that then moves into it would never re-report).
    discard

  elif pair == {kBoulder, kDirt} or pair == {kBoulder, kWall} or
      (firstKind == kBoulder and secondKind == kBoulder):
    let
      boulder = pick(firstKind, secondKind, kBoulder,
                     contact.first, contact.second)
      other = pick(firstKind, secondKind, kDirt,
                   contact.first, contact.second)
    # A boulder landing on another boulder is the classic Boulder Dash
    # thud: neither body alone may be moving fast (the lower one can be
    # at rest), so measure the closing speed of the pair. `other` is the
    # non-boulder object in the dirt/wall cases.
    var impact: float32
    if firstKind == kBoulder and secondKind == kBoulder:
      let a = sampledSpeed(contact.first)
      let b = sampledSpeed(contact.second)
      impact = abs(a.x - b.x) + abs(a.y - b.y)
    else:
      impact = impactSpeed(boulder)
    # Rock-on-rock gets its own shorter throttle: a cluster of boulders
    # settling together should rattle, not be silent because one thud
    # consumed a global 100ms window.
    let
      rockOnRock = firstKind == kBoulder and secondKind == kBoulder
      interval =
        if rockOnRock: ThudInterval * 0.5'f32
        else: ThudInterval
      minSpeed =
        # One-cell free fall under Gravity 1400 reaches ~300 units/s, so
        # the generic 330 threshold would mute every short rock-on-rock
        # drop. 180 still ignores gentle resting contacts.
        if rockOnRock: ThudMinSpeed * 0.55'f32
        else: ThudMinSpeed
    if impact > minSpeed and
        gs.worldClockTime - gs.lastThud >= interval:
      gs.lastThud = gs.worldClockTime
      gs.thudCount += 1
      if rockOnRock:
        gs.rockRockThudCount += 1
      world.playSound(boulder, boulderImpactSound(boulder))
    # A resting boulder beds into refined sand: it slowly eats the grain
    # it rests on, dust and all. Coarse blocks never sink.
    if objectKind(other).startsWith("SandFine"):
      if gs.worldClockTime - gs.lastSink >= 0.35:
        gs.lastSink = gs.worldClockTime
        world.destroySmallSand(other)

  elif pair == {kDiamond, kDirt} or pair == {kDiamond, kWall} or
      pair == {kDiamond, kBoulder} or pair == {kDiamond, kDiamond}:
    let gem = pick(firstKind, secondKind, kDiamond,
                   contact.first, contact.second)
    if impactSpeed(gem) > ClinkMinSpeed and
        gs.worldClockTime - gs.lastClink >= ClinkInterval:
      gs.lastClink = gs.worldClockTime
      world.playSound(gem, "ClinkSound")

proc processContacts*() =
  ## Resolve digging and sand contact before testing creature lethality.
  ## Box2D can report both contacts in either order in the same step.
  var encounters: seq[Contact]
  for contact in pendingContacts:
    if world.isDestroyed(contact.first) or world.isDestroyed(contact.second):
      continue
    if {kindOf(contact.first), kindOf(contact.second)} == {kPlayer, kCreature}:
      encounters.add(contact)
    else:
      processContact(contact)
  for contact in encounters:
    processContact(contact)
  pendingContacts.setLen(0)
