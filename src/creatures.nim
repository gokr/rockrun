## Fireflies and butterflies: classic Boulder Dash wall huggers.
##
## The original steering rule: at every cell centre a creature first
## tries to turn to its preferred side (fireflies LEFT, butterflies
## RIGHT), then goes straight, and only if both are blocked it turns the
## other way on the spot. That is what makes them trace the edge of the
## open space - fireflies counter-clockwise, butterflies clockwise -
## instead of flying straight lines. They move smoothly between cell
## centres as small physics bodies and make their turning decision only
## when they reach a cell centre: the deterministic grid behaviour of
## the original, physical on the way there. Creatures treat each other
## as solid and never share a cell.
##
## Crushing one with a falling boulder turns it into a burst of diamonds.
import math
import norx
import game
import world

type
  CreatureKind* = enum
    ckFirefly
    ckButterfly

  Creature* = object
    obj*: ptr orxOBJECT
    kind*: CreatureKind
    cellX*, cellY*: int
    dirX*, dirY*: int
    targetX*, targetY*: int
    speed*: float32
    stuckTime*: float32 ## accumulated stall time (see StuckLimit)
    legStartDist*: float32 ## distance to target at the start of the leg
    legTime*: float32 ## time since the leg baseline was taken
    wakeTimer*: float32 ## daze after the blocking sand is dug away
    wasTouchingSand*: bool ## pressed against sand (set by contacts)

var
  creatures*: seq[Creature]

const
  FireflySpeed* = 90.0'f32
  ButterflySpeed* = 115.0'f32
  ArrivalDistance = 6.0'f32
  ## How long a creature freed from sand (its blocking wall was dug
  ## away) stays dazed: classic BD's reaction window when digging into
  ## a hidden creature.
  WakeTime = 0.4'f32
  ## Stuck detection: the distance to the target cell must shrink by at
  ## least StuckMinProgress px per StuckWindow seconds. Windowed and
  ## time-based on purpose - per-frame thresholds break at high clock
  ## rates (the core clock runs at display frequency, e.g. 240Hz).
  StuckWindow = 0.35'f32
  StuckMinProgress = 4.0'f32
  StuckLimit = 0.5'f32
  ## A boulder whose centre is within this many pixels of a creature's
  ## centre (plus the boulder's own radius) counts as touching it for the
  ## crush test. Creature bodies are 11px, pebbles 11.5px, classic 16px.
  CreatureCrushReach = 13.0'f32
  ## A boulder moving toward a creature faster than this crushes it.
  ## Pushing a boulder rolls it at ~200px/s and a fall reaches ~300px/s,
  ## while a resting boulder reads 0 - so anything that genuinely moves
  ## into a creature pops it, from any direction.
  CreatureCrushSpeed = 40.0'f32

proc blockedAt(cx, cy: int): bool =
  ## True when a cell stops a creature: outside, wall, or any sand.
  if cx < 0 or cx >= worldW or cy < 0 or cy >= worldH:
    return true
  if world.walls[cy * worldW + cx]:
    return true
  let cell = world.sandCells[cy * worldW + cx]
  if cell.refined:
    result = world.grainCounts[cy * worldW + cx] > 0
  else:
    result = cell.big != nil

proc turnLeft(dx, dy: int): tuple[x, y: int] = (dy, -dx)
proc turnRight(dx, dy: int): tuple[x, y: int] = (-dy, dx)

proc occupiedByCreature(cx, cy, ignoreIndex: int): bool =
  ## True when another live creature occupies (or is moving into) cell
  ## (cx, cy). Keeps creatures from targeting the same cell.
  for index, other in creatures:
    if index == ignoreIndex:
      continue
    if other.obj == nil or world.isDestroyed(other.obj):
      continue
    if (other.cellX == cx and other.cellY == cy) or
        (other.targetX == cx and other.targetY == cy):
      return true
  result = false

proc blockedFor(creatureIndex, cx, cy: int): bool =
  ## Static obstruction plus other creatures for one steering creature.
  blockedAt(cx, cy) or occupiedByCreature(cx, cy, creatureIndex)

proc chooseDirection(creature: var Creature; creatureIndex: int) =
  ## Classic Boulder Dash wall-hugging at a cell centre: try the
  ## preferred turn first (left for fireflies, right for butterflies),
  ## then straight ahead. If both are blocked, stay in the cell and turn
  ## the other way so the next decision starts from the new heading.
  ## Trying the turn first is what makes creatures follow the edge of
  ## the open space instead of flying straight until they hit a wall.
  let (dx, dy) = (creature.dirX, creature.dirY)
  var turn, away: tuple[x, y: int]
  if creature.kind == ckFirefly:
    turn = turnLeft(dx, dy)
    away = turnRight(dx, dy)
  else:
    turn = turnRight(dx, dy)
    away = turnLeft(dx, dy)
  for option in [turn, (dx, dy)]:
    let nx = creature.cellX + option.x
    let ny = creature.cellY + option.y
    if not blockedFor(creatureIndex, nx, ny):
      creature.dirX = option.x
      creature.dirY = option.y
      creature.targetX = nx
      creature.targetY = ny
      return
  # Both blocked: rotate on the spot and wait for the next decision.
  creature.dirX = away.x
  creature.dirY = away.y
  creature.targetX = creature.cellX
  creature.targetY = creature.cellY

proc spawnCreature*(configName: string; cx, cy: int;
                    kind: CreatureKind): ptr orxOBJECT =
  ## Spawns a creature at a cell center; its initial direction is chosen
  ## against the occupancy map so it never starts pressing into a wall.
  result = objectCreateFromConfig(configName)
  if result != nil:
    let position = world.cellWorld(cx, cy)
    discard result.setPosition(
      newVector(position.fX, position.fY, world.CreatureZ))
    discard result.addFX("SparkleFX")
    let index = creatures.len
    creatures.add(Creature(obj: result, kind: kind, cellX: cx, cellY: cy,
                           dirX: 1, dirY: 0, targetX: cx + 1, targetY: cy,
                           speed: (if kind == ckFirefly: FireflySpeed
                                   else: ButterflySpeed)))
    chooseDirection(creatures[index], index)

proc explodeCreature*(gameObject: ptr orxOBJECT) =
  ## A boulder crushed the creature, classic Boulder Dash style: a
  ## butterfly bursts into diamonds, a firefly explodes to empty space
  ## and leaves nothing behind. The creature record is removed from
  ## tracking so later frames never dereference the destroyed object.
  if gameObject == nil or world.isDestroyed(gameObject):
    return
  var kind = (if objectKind(gameObject) == "Firefly": ckFirefly
              else: ckButterfly)
  for index in countdown(creatures.high, 0):
    if creatures[index].obj == gameObject:
      kind = creatures[index].kind
      creatures.delete(index)
  let position = gameObject.getWorldPosition()
  let hero = world.playerObj()
  if kind == ckFirefly:
    world.spawnBurst("DustPuff", position, 6)
    if hero != nil:
      discard hero.addSound("ExplodeSound")
  else:
    world.spawnBurst("GemSparkle", position, 5)
    if hero != nil:
      discard hero.addSound("GlassSound")
    for offset in world.SubOffsets:
      let spot = newVector(position.fX + offset.x, position.fY + offset.y, 0.0)
      let (cx, cy) = world.cellOf(spot)
      var spawn = spot
      if blockedAt(cx, cy):
        # Never push gems inside static sand; pile them on the creature spot.
        spawn = position
      let gem = objectCreateFromConfig("Diamond")
      if gem != nil:
        discard gem.setPosition(spawn)
        discard gem.addFX("SparkleFX")
        world.gems.add(gem)
  world.destroyObject(gameObject)
  gs.hudDirty = true

proc crushCreaturesByBoulders*() =
  ## Per-frame crush test for creatures: any boulder actually moving onto
  ## a creature pops it, whatever direction it comes from. Contact events
  ## only fire when two bodies first touch, so a boulder resting against a
  ## creature that is then pushed into it (or a creature running into a
  ## resting boulder that then moves) never re-reports - proximity plus
  ## the boulder's own velocity catches those cases too.
  var index = creatures.high
  while index >= 0:
    let creature = creatures[index]
    if creature.obj != nil and not world.isDestroyed(creature.obj):
      let cpos = creature.obj.getWorldPosition()
      for boulder in world.boulders:
        if world.isDestroyed(boulder):
          continue
        let bpos = boulder.getWorldPosition()
        let dx = cpos.fX - bpos.fX
        let dy = cpos.fY - bpos.fY
        let dist = hypot(dx, dy)
        let shot = boulder.getSize()
        let scale = boulder.getScale()
        let radius = 0.5'f32 * shot.fX * scale.fX
        if dist > CreatureCrushReach + radius:
          continue
        let speed = boulder.getSpeed()
        if speed.fX * dx + speed.fY * dy >
            CreatureCrushSpeed * max(dist, 1.0'f32):
          explodeCreature(creature.obj)
          break
    dec index

proc spawnPending*() =
  ## Instantiates all creatures recorded by world level parsing.
  for pending in world.pendingCreatures:
    let kind = (if pending.config == "Firefly": ckFirefly else: ckButterfly)
    discard spawnCreature(pending.config, pending.x, pending.y, kind)

proc markTouchingSand*(gameObject: ptr orxOBJECT) =
  ## A physics contact pressed this creature against sand (set while the
  ## contact queue is drained; consumed by updateCreatures).
  for creature in creatures.mitems:
    if creature.obj == gameObject:
      creature.wasTouchingSand = true
      return

proc isDazed*(gameObject: ptr orxOBJECT): bool =
  ## True while the creature is in the wake-up daze (it can neither move
  ## nor kill).
  for creature in creatures:
    if creature.obj == gameObject:
      return creature.wakeTimer > 0.0
  false

proc updateCreatures*(deltaTime: float32) =
  ## Drives creature steering and smooth movement.
  for index in 0 ..< creatures.len:
    let creature = addr creatures[index]
    if creature[].obj == nil or world.isDestroyed(creature[].obj):
      continue
    # Wake-up daze: pressed against sand keeps the daze alive; once the
    # sand is dug away the timer runs out and the creature resumes.
    if creature[].wasTouchingSand:
      creature[].wakeTimer = WakeTime
      creature[].wasTouchingSand = false
    if creature[].wakeTimer > 0.0:
      creature[].wakeTimer = max(0.0'f32, creature[].wakeTimer - deltaTime)
      discard creature[].obj.setSpeed(newVector(0.0, 0.0, 0.0))
      continue
    # If the current target became blocked (e.g. sand refined, a wall
    # neighbour carved, or another creature moved in), re-steer instead
    # of pressing against it.
    if blockedFor(index, creature[].targetX, creature[].targetY):
      chooseDirection(creature[], index)
    let position = creature[].obj.getWorldPosition()
    let target = world.cellWorld(creature[].targetX, creature[].targetY)
    let dx = target.fX - position.fX
    let dy = target.fY - position.fY
    let dist = abs(dx) + abs(dy)

    # Stuck detection over a time window: a healthy leg towards the target
    # cell shrinks the distance steadily; stalling against a boulder or a
    # wall edge does not. Frame-rate independent.
    creature[].legTime += deltaTime
    if creature[].legTime >= StuckWindow:
      creature[].legTime = 0.0
      if dist >= creature[].legStartDist - StuckMinProgress:
        creature[].stuckTime += StuckWindow
      else:
        creature[].stuckTime = 0.0
      creature[].legStartDist = dist

    if dist <= ArrivalDistance:
      creature[].cellX = creature[].targetX
      creature[].cellY = creature[].targetY
      chooseDirection(creature[], index)
      creature[].stuckTime = 0.0
      creature[].legTime = 0.0
    elif creature[].stuckTime > StuckLimit:
      creature[].stuckTime = 0.0
      chooseDirection(creature[], index)
    # Aim at the (possibly re-steered) target.
    let aim = world.cellWorld(creature[].targetX, creature[].targetY)
    let adx = aim.fX - position.fX
    let ady = aim.fY - position.fY
    let length = max(1.0'f32, hypot(adx, ady))
    discard creature[].obj.setSpeed(newVector(
      adx / length * creature[].speed, ady / length * creature[].speed, 0.0))
    if dist <= ArrivalDistance:
      # Baseline for the new leg: distance to the freshly chosen target.
      creature[].legStartDist = abs(adx) + abs(ady)

proc clearCreatures*() =
  ## Drops creature tracking before a world reload destroys the objects.
  creatures.setLen(0)
