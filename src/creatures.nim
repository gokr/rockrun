## Fireflies keep terrain to their left, butterflies to their right.
## In open space they fly straight until they find an edge.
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
    blockedCells: array[4, bool] ## refreshed on entering each cell

var
  creatures*: seq[Creature]

const
  FireflySpeed* = 90.0'f32
  ButterflySpeed* = 115.0'f32
  ArrivalDistance = 6.0'f32
  ## Grace period after digging into an occupied passage.
  WakeTime = 0.6'f32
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

proc turnLeft(dx, dy: int): tuple[x, y: int] = (dy, -dx)
proc turnRight(dx, dy: int): tuple[x, y: int] = (-dy, dx)

const NeighbourDirs: array[4, tuple[x, y: int]] =
  [(x: 1, y: 0), (x: -1, y: 0), (x: 0, y: 1), (x: 0, y: -1)]

proc blockedNeighbours(creature: Creature): array[4, bool] =
  ## Snapshot the terrain around the current patrol cell.
  for i, (dx, dy) in NeighbourDirs:
    result[i] = world.cellBlocked(creature.cellX + dx, creature.cellY + dy)

proc justUncovered(creature: Creature): bool =
  ## Check at contact time too: player contact can precede steering.
  for i, (dx, dy) in NeighbourDirs:
    if creature.blockedCells[i] and
        not world.cellBlocked(creature.cellX + dx, creature.cellY + dy):
      return true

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
  world.cellBlocked(cx, cy) or occupiedByCreature(cx, cy, creatureIndex)

proc chooseDirection(creature: var Creature; creatureIndex: int; stalled = false) =
  ## Turn into an opening only when rounding a real corner. The cell
  ## behind and to the side is the wall we just passed. Without it,
  ## turning into free space at every step creates a four-cell orbit.
  let (dx, dy) = (creature.dirX, creature.dirY)
  var turn, away: tuple[x, y: int]
  if creature.kind == ckFirefly:
    turn = turnLeft(dx, dy)
    away = turnRight(dx, dy)
  else:
    turn = turnRight(dx, dy)
    away = turnLeft(dx, dy)
  let corner = world.cellBlocked(creature.cellX - dx + turn.x,
                                 creature.cellY - dy + turn.y)
  let forward = (x: dx, y: dy)
  let reverse = (x: -dx, y: -dy)
  let options = if corner: [turn, forward, away, reverse]
                else: [forward, away, turn, reverse]
  for option in options:
    let nx = creature.cellX + option.x
    let ny = creature.cellY + option.y
    # The physics solver may have stopped us at a rock or gem not in the grid.
    if stalled and nx == creature.targetX and ny == creature.targetY:
      continue
    if not blockedFor(creatureIndex, nx, ny):
      creature.dirX = option.x
      creature.dirY = option.y
      creature.targetX = nx
      creature.targetY = ny
      return
  # Fully enclosed: rotate on the spot and wait for the next decision.
  creature.dirX = away.x
  creature.dirY = away.y
  creature.targetX = creature.cellX
  creature.targetY = creature.cellY

proc spawnCreature*(configName: string; cx, cy: int;
                    kind: CreatureKind): ptr orxOBJECT =
  ## Spawns a creature at a cell center; its initial direction is chosen
  ## against the occupancy map so it never starts pressing into a wall.
  if world.cellBlocked(cx, cy) or occupiedByCreature(cx, cy, -1):
    return nil
  result = objectCreateFromConfig(configName)
  if result != nil:
    let position = world.cellWorld(cx, cy)
    discard result.setPosition(
      newVector(position.fX, position.fY, world.CreatureZ))
    discard result.addFX("SparkleFX")
    let index = creatures.len
    creatures.add(Creature(obj: result, kind: kind, cellX: cx, cellY: cy,
                           dirX: 1, dirY: 0, targetX: cx, targetY: cy,
                           speed: (if kind == ckFirefly: FireflySpeed
                                   else: ButterflySpeed)))
    creatures[index].blockedCells = blockedNeighbours(creatures[index])
    # Choose the first leg on update, after all spawn cells are reserved.

proc explodeCreature*(gameObject: ptr orxOBJECT)
  ## Forward declaration: hurtAround chains other creatures through it.

const
  FireflyBlastRadius* = 2
  ## Firefly blast is 5x5 (radius 2 around the creature's cell).

proc hurtAround(position: orxVECTOR; cellX, cellY, radius: int) =
  ## Everything caught in a firefly blast dies: heroes and other creatures
  ## (chained - each one explodes too, but with a mark so a chain cannot
  ## recurse forever), and boulders shatter into nothing.
  let blastRadius = radius.float32 * CellSize
  for hero in world.players:
    if hero.obj == nil or hero.down or hero.invulnTimer > 0.0:
      continue
    let hp = hero.obj.getWorldPosition()
    if abs(hp.fX - position.fX) <= blastRadius and
        abs(hp.fY - position.fY) <= blastRadius:
      discard world.killPlayer(hero.index, "Blown up by a firefly")
  # Other creatures in the blast are simply consumed - the original has no
  # chain explosions (BDCFF creatureInfo: "Chain explosions do not occur (a
  # butterfly caught in another butterfly's explosion does not in turn
  # explode, creating even more diamonds)"). Their records are dropped so
  # nothing dereferences the destroyed bodies.
  var kept: seq[Creature]
  for creature in creatures:
    if creature.obj != nil and not world.isDestroyed(creature.obj):
      let cp = creature.obj.getWorldPosition()
      if abs(cp.fX - position.fX) <= blastRadius and
          abs(cp.fY - position.fY) <= blastRadius:
        world.destroyObject(creature.obj)
        continue
    kept.add(creature)
  creatures = kept
  # Boulders in the blast shatter.
  let bouldersCopy = world.boulders
  for boulder in bouldersCopy:
    if boulder == nil or world.isDestroyed(boulder):
      continue
    let bp = boulder.getWorldPosition()
    if abs(bp.fX - position.fX) <= blastRadius and
        abs(bp.fY - position.fY) <= blastRadius:
      world.destroyObject(boulder)

proc explodeCreature*(gameObject: ptr orxOBJECT) =
  ## A boulder crushed the creature, classic Boulder Dash style: a
  ## butterfly bursts into diamonds, a firefly explodes to empty space
  ## and leaves nothing behind. Either way the blast wrecks the 3x3
  ## cells around it (brick walls, sand and amoeba; steel survives) -
  ## see world.blastArea. The creature record is removed from tracking so
  ## later frames never dereference the destroyed object.
  if gameObject == nil or world.isDestroyed(gameObject):
    return
  var kind = (if objectKind(gameObject) == "Firefly": ckFirefly
              else: ckButterfly)
  for index in countdown(creatures.high, 0):
    if creatures[index].obj == gameObject:
      kind = creatures[index].kind
      creatures.delete(index)
  let position = gameObject.getWorldPosition()
  let (cellX, cellY) = world.cellOf(position)
  let hero = world.playerObj()
  if kind == ckFirefly:
    # A firefly is the dangerous one: a real explosion, not a puff. Bigger
    # blast (5x5), a heavy dust storm plus a fireball, screen shake, and
    # everything caught in it dies - heroes, other creatures (chained),
    # and boulders shatter.
    world.spawnBurst("DustPuff", position, 18)
    world.spawnBurst("Explosion", position, 10)
    if hero != nil:
      discard hero.addSound("ExplodeSound")
    gs.shake = max(gs.shake, 14.0'f32)
    discard world.blastArea(cellX, cellY, toDiamonds = false,
                            radius = FireflyBlastRadius, hurtHeroes = true)
    hurtAround(position, cellX, cellY, FireflyBlastRadius)
  else:
    # A butterfly is the useful one: it bursts into diamonds and, if the
    # blast reaches the slime, crystallises the whole amoeba colony.
    world.spawnBurst("GemSparkle", position, 8)
    if hero != nil:
      discard hero.addSound("GlassSound")
    discard world.blastArea(cellX, cellY, toDiamonds = true, radius = 1)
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
      return creature.wakeTimer > 0.0 or creature.wasTouchingSand or
        justUncovered(creature)
  # Never let an untracked body kill a hero.
  true

proc updateCreatures*(deltaTime: float32) =
  ## Drives creature steering and smooth movement.
  for index in 0 ..< creatures.len:
    let creature = addr creatures[index]
    if creature[].obj == nil or world.isDestroyed(creature[].obj):
      continue
    # Wake-up daze: pressed against sand keeps the daze alive; once the
    # sand is dug away the timer runs out and the creature resumes.
    if creature[].wasTouchingSand or justUncovered(creature[]):
      creature[].wakeTimer = WakeTime
      creature[].wasTouchingSand = false
    creature[].blockedCells = blockedNeighbours(creature[])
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
      creature[].blockedCells = blockedNeighbours(creature[])
      chooseDirection(creature[], index)
      creature[].stuckTime = 0.0
      creature[].legTime = 0.0
    elif creature[].stuckTime > StuckLimit:
      creature[].stuckTime = 0.0
      chooseDirection(creature[], index, stalled = true)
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
  ## These bodies are owned here, not in world.clearWorld's terrain lists.
  for creature in creatures:
    world.destroyObject(creature.obj)
  creatures.setLen(0)
