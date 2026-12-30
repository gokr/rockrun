## Player movement, digging and animation for Rockrun.
##
## Each hero is a dynamic physics body: movement is applied as an
## absolute velocity so the player can push boulders naturally through
## physics and climb through sand (by digging it away). Gravity is off
## (classic Boulder Dash movement), so vertical motion is pure input.
## All per-player state (animation, dig timers) lives on the `Player`
## record in world.nim; this module only applies inputs to heroes.
import options
import std/strutils
import math
import norx
import game
import world

var
  movementOverride*: array[4, Option[(float32, float32)]]
  ## When set (startup test), replaces live input for that player.
  animSawDig* = false
  ## Set when the dig swing animation has been triggered at least once.

proc isPlayerOne(player: Player): bool =
  ## P1 keeps the classic unsuffixed input bindings; later players get
  ## their own suffix (P2, P3, P4).
  player.inputSet == "" or player.inputSet == "P1"

proc isDefaultAnim(player: Player): bool =
  ## Animation names follow the chosen MINER, not the input slot: Finn's
  ## strip uses Idle/Run/Dig, the other three use the P2/P3/P4 suffix.
  ## That way controller 2 can play Finn (or anyone) without breaking its
  ## animation names.
  player.character <= 0

proc inputName(player: Player; base: string): string =
  ## ORX action name for one hero's input: P1 keeps the classic
  ## unsuffixed bindings (MoveLeft, ...), later players get a suffix
  ## (MoveLeftP2, ...) bound to their own keys/controller.
  if isPlayerOne(player):
    base
  else:
    base & player.inputSet

proc clampAxis(value: float32): float32 =
  ## Applies the dead zone to an analog stick axis.
  if abs(value) < Deadzone:
    0.0
  else:
    clamp(value, -1.0'f32, 1.0'f32)

proc inputDirection*(player: Player): tuple[x, y: float32] =
  ## Combined direction from d-pad/keys and the analog stick for one hero.
  if player.index >= 0 and player.index < movementOverride.len and
      movementOverride[player.index].isSome:
    return movementOverride[player.index].get

  var
    dx, dy: float32
  if isActive(inputName(player, "MoveLeft")): dx -= 1.0
  if isActive(inputName(player, "MoveRight")): dx += 1.0
  if isActive(inputName(player, "MoveUp")): dy -= 1.0
  if isActive(inputName(player, "MoveDown")): dy += 1.0

  dx += clampAxis(getValue(inputName(player, "MoveXAxis")))
  dy += clampAxis(getValue(inputName(player, "MoveYAxis")))

  dx = clamp(dx, -1.0'f32, 1.0'f32)
  dy = clamp(dy, -1.0'f32, 1.0'f32)
  if dx != 0.0 and dy != 0.0:
    let inv = 1.0'f32 / hypot(dx, dy)
    dx *= inv
    dy *= inv
  (dx, dy)

proc boulderAhead(player: Player; dx: float32): bool =
  ## Is there a boulder right where the player is pushing?
  let position = player.obj.getWorldPosition()
  for boulder in world.boulders:
    if world.isDestroyed(boulder):
      # Stale tracking entry (freed or reused object): skip, never
      # dereference it.
      continue
    let rockPosition = boulder.getWorldPosition()
    if abs(rockPosition.fY - position.fY) < 28.0 and
        (rockPosition.fX - position.fX) * dx > 12.0 and
        (rockPosition.fX - position.fX) * dx < 52.0:
      return true
  result = false

const
  CoopReach* = 140.0'f32
  ## How far in front of a hero a boulder still counts as "heaving it with
  ## the others". Four cells: heroes line up one behind the other (they
  ## collide, so two can never share a cell), so the back hero is 64-96
  ## units from the rock.
  CoopTouchReach* = 56.0'f32
  ## How close a hero has to be to actually lean on the rock. This is the
  ## ONLY distance at which a lone hero's push is blocked: a hero walking
  ## up to the boulder must be able to move freely until it touches it
  ## (blocking at CoopReach froze the hero 4 cells away, which felt like an
  ## invisible wall).
  CoopPushSpeed* = 120.0'f32
  ## Slide speed of a co-op boulder that two heroes are heaving together.

proc coopBoulderAhead(player: Player; dx, dy: float32;
                     reach = CoopReach): ptr orxOBJECT =
  ## The co-op boulder this hero is shoving, if any (horizontal pushes
  ## only: a boulder above is dug/gravity territory, never a push).
  if abs(dy) > 0.1'f32 or abs(dx) < 0.1'f32:
    return nil
  let position = player.obj.getWorldPosition()
  for boulder in world.boulders:
    if world.isDestroyed(boulder):
      continue
    if objectKind(boulder) != "BoulderCoop":
      continue
    let rockPosition = boulder.getWorldPosition()
    let ahead = (rockPosition.fX - position.fX) * dx
    if abs(rockPosition.fY - position.fY) < 28.0 and
        ahead > 12.0 and ahead < reach:
      return boulder
  result = nil

type
  CoopPush* = object
    boulder*: ptr orxOBJECT
    dirX*: float32

proc countCoopPushes*(push: CoopPush): int =
  ## How many heroes are pushing this boulder in this direction.
  var count = 0
  for other in world.players:
    if other.obj == nil or other.down or other.respawnTimer > 0.0:
      continue
    let (ox, oy) = inputDirection(other)
    if abs(oy) > 0.1'f32 or abs(ox) < 0.1'f32:
      continue
    if (ox > 0.0) != (push.dirX > 0.0):
      continue
    if coopBoulderAhead(other, ox, oy) == push.boulder:
      inc count
  result = count

proc coopPushBlocked*(player: Player; dx, dy: float32): bool =
  ## True when this hero is leaning on a co-op boulder that too few heroes
  ## are heaving: the push is blocked (the hero just stands there) so a
  ## lone hero cannot creep the rock along. Only a hero actually TOUCHING
  ## the rock is blocked - walking up to it is always free.
  if dx == 0.0'f32:
    return false
  let boulder = coopBoulderAhead(player, dx, dy, CoopTouchReach)
  if boulder == nil:
    return false
  result = countCoopPushes(CoopPush(boulder: boulder, dirX: dx)) < 2

proc driveCoopBoulders*() =
  ## Called once per frame after all heroes moved: a co-op boulder that at
  ## least two heroes push together slides along; one that fewer shove
  ## stays exactly put.
  for boulder in world.boulders:
    if world.isDestroyed(boulder):
      continue
    if objectKind(boulder) != "BoulderCoop":
      continue
    var push = CoopPush(boulder: boulder, dirX: 0.0'f32)
    var bestCount = 0
    for other in world.players:
      if other.obj == nil or other.down or other.respawnTimer > 0.0:
        continue
      let (ox, oy) = inputDirection(other)
      let rock = coopBoulderAhead(other, ox, oy)
      if rock != boulder:
        continue
      let n = countCoopPushes(CoopPush(boulder: boulder, dirX: ox))
      if n > bestCount:
        bestCount = n
        push.dirX = ox
    if bestCount >= 2:
      let speed = boulder.getSpeed()
      discard boulder.setSpeed(
        newVector(push.dirX * CoopPushSpeed, speed.fY, 0.0'f32))
    else:
      # Not enough hands: no driven speed. The bodies still touch (the
      # hero's push is blocked in updatePlayer), so nothing creeps.
      let speed = boulder.getSpeed()
      if abs(speed.fX) > 0.01'f32:
        discard boulder.setSpeed(newVector(0.0'f32, speed.fY, 0.0'f32))

proc playAnim(player: var Player; animName: string) =
  if player.obj != nil and player.currentAnim != animName:
    player.currentAnim = animName
    # Non-Finn miners use per-character animation names (IdleP2,
    # RunP2, DigP2, ...) because ORX registers animations globally and
    # shared names would make heroes reuse each other's anims.
    let fullName =
      (if isDefaultAnim(player): animName
       else: animName & "P" & $(player.character + 1))
    let status = player.obj.setCurrentAnim(fullName.cstring)
    when defined(debugAnim):
      echo "ANIM -> ", animName, " status=", status, " orx=",
           $player.obj.getCurrentAnim()
    # Trust ORX, not the intent: an AnimationSet link with an immediate
    # cut (".Idle" on the Dig link) makes setCurrentAnim return success
    # while ORX falls straight back to Idle in the same frame, so the
    # dig swing never reached the screen. The startup test asserts
    # animSawDig, which now only passes if ORX really shows Dig.
    if animName == "Dig" and status == orxSTATUS(STATUS_SUCCESS) and
        ($player.obj.getCurrentAnim()).find("Dig") >= 0:
      animSawDig = true

proc applyFacing(player: var Player; dx: float32) =
  ## Mirrors the hero sprite so it faces the way it moves. The miner strips
  ## are drawn front-on with an asymmetric arm/leg stance, so a horizontal
  ## flip reads as "facing left" instead of sliding sideways.
  if dx == 0.0'f32 or player.obj == nil:
    return
  let want = if dx < 0.0'f32: -1 else: 1
  if want == player.facing:
    return
  player.facing = want
  discard player.obj.setFlip(want < 0, false)

proc updatePlayer*(player: var Player; deltaTime: float32) =
  ## Applies movement, digging, animation and push feedback for one hero.
  if player.obj == nil or gs.phase != phPlaying:
    return
  if player.respawnTimer > 0.0:
    # Corpse: waits out the respawn delay at the death spot.
    return

  let (dx, dy) = inputDirection(player)
  applyFacing(player, dx)
  let previousSpeed = player.obj.getSpeed()
  var speed = previousSpeed
  speed.fX = dx * PlayerSpeed
  # Co-op boulder: one hero cannot shove it. Block the push (the hero just
  # leans on it) unless enough hands are on the rock - this is what keeps a
  # lone hero from creeping the heavy body forward by leaning on it. Only
  # at touching distance: from further away the hero walks as normal.
  if coopPushBlocked(player, dx, dy):
    speed.fX = 0.0'f32
    world.dugThisFrame = 0
    discard player.obj.setSpeed(speed)
    if player.digAnimTimer > 0.0:
      player.digAnimTimer -= deltaTime
    elif player.digAnimTimer <= 0.0:
      playAnim(player, "Run")
    if gs.worldClockTime - gs.lastPush >= PushInterval:
      gs.lastPush = gs.worldClockTime
      world.playSound(player.obj, "PushSound")
    return
  # Anti-gravity player: vertical position changes only through input.
  speed.fY = dy * PlayerSpeed
  discard player.obj.setSpeed(speed)
  when defined(testForceMove):
    var force = newVector(dx * 9000.0, 0.0, 0.0)
    discard player.obj.applyForce(addr force, nil)
  world.dugThisFrame = 0
  digAround(player.obj.getWorldPosition(), dx, dy, player.obj)
  let dug = world.dugThisFrame > 0

  # Animation state machine: dig swing while digging, run while moving,
  # idle otherwise.
  if player.digAnimTimer > 0.0:
    player.digAnimTimer -= deltaTime
    if player.digAnimTimer <= 0.0 and dx == 0.0 and dy == 0.0:
      playAnim(player, "Idle")
  if dug and player.digAnimTimer <= 0.0:
    # Every other dig triggers the swing animation, so repeated digging
    # doesn't look frantic.
    player.digFlip = not player.digFlip
    if player.digFlip:
      # 3 frames at ~0.12s; retriggers while the player keeps digging.
      player.digAnimTimer = 0.36
      playAnim(player, "Dig")
  elif player.digAnimTimer <= 0.0:
    if dx != 0.0 or dy != 0.0:
      playAnim(player, "Run")
    else:
      playAnim(player, "Idle")

  # Push feedback when squeezed against a boulder: we order the player to
  # move but physical velocity barely follows because a boulder is ahead.
  if dx != 0.0 and abs(previousSpeed.fX) < 60.0 and boulderAhead(player, dx) and
      gs.worldClockTime - gs.lastPush >= PushInterval:
    gs.lastPush = gs.worldClockTime
    world.playSound(player.obj, "PushSound")
