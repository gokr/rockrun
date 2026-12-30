## The amoeba: a classic Boulder Dash slime that grows.
##
## Rules straight from the original (C64 disassembly `ProcessAmoeba` at
## $6fd0, and gdash's `CaveRendered::iterate`):
##
## * Every tick each live amoeba cell may grow by ONE cell, into empty
##   space or dirt, at a small probability (the original masks a random
##   byte: 4/128 early in the cave, 4/16 once the "3 percent" timer ran
##   out - that is the classically feared runaway growth).
## * If no amoeba cell could grow on the previous tick the slime is
##   enclosed and every cell turns into a diamond - the reward for
##   walling it in.
## * Once the amoeba has more than 200 cells it is too big and every
##   cell turns into a boulder - the punishment for letting it run.
##
## Rockrun runs at a real-time clock, so the tick is a fixed 1/10 s.
## Growth consumes sand (it becomes amoeba), which is done through
## world.clearCell so the physics bodies stay consistent, and every
## replacement object is queued for the next frame (world.flushPending-
## Spawns) so nothing spawns inside a body that is only deleted at end
## of frame.
import norx
import random
import world
import creatures

const
  ## Simulation ticks per second: the original's cave tick rate.
  AmoebaTickInterval = 0.10'f32
  ## Cell count at which the slime is "too big" and turns into boulders.
  AmoebaMaxCells* = 200
  ## Growth probability per cell per tick: `(random & 0x7f) < 4`.
  AmoebaGrowChanceSlow = 4.0 / 128.0
  ## ... and after the ramp: `(random & 0x0f) < 4`.
  AmoebaGrowChanceFast = 4.0 / 16.0
  ## Seconds the slow growth phase lasts before it speeds up.
  AmoebaRampTime = 40.0'f32
  ## Chest-high wall: the four orthogonal neighbours, in the original's
  ## up-left-right-down order.
  AmoebaDirs: array[4, tuple[x, y: int]] =
    [(x: 0, y: -1), (x: -1, y: 0), (x: 1, y: 0), (x: 0, y: 1)]

type
  AmoebaState* = enum
    asGone ## no live amoeba cells
    asAlive ## growing
    asEnclosed ## turned into diamonds
    asTooBig ## turned into boulders

var
  tickTimer: float32
  elapsed: float32
  couldGrowLast = true
  cellCountLast = 0
  lastOutcome*: AmoebaState = asGone
  rng = initRand(0xA30EBA)

proc liveCells(): seq[tuple[x, y: int]] =
  ## Every cell currently holding a live amoeba.
  for y in 0 ..< world.worldH:
    for x in 0 ..< world.worldW:
      if world.blockKindAt(x, y) == cbAmoeba:
        result.add((x: x, y: y))

proc entityAt(x, y: int): bool =
  ## True when a dynamic thing sits in the cell: boulder, gem, hero or
  ## creature. Amoeba never grows over those (the original only checks
  ## for empty space / dirt).
  if x < 0 or x >= world.worldW or y < 0 or y >= world.worldH:
    return true
  let center = world.cellWorld(x, y)
  for boulder in world.boulders:
    if not world.isDestroyed(boulder):
      let position = boulder.getWorldPosition()
      if abs(position.fX - center.fX) < 20.0 and
          abs(position.fY - center.fY) < 20.0:
        return true
  for gem in world.gems:
    if not world.isDestroyed(gem):
      let position = gem.getWorldPosition()
      if abs(position.fX - center.fX) < 20.0 and
          abs(position.fY - center.fY) < 20.0:
        return true
  for hero in world.players:
    if hero.obj != nil and not hero.down:
      let position = hero.obj.getWorldPosition()
      if abs(position.fX - center.fX) < 26.0 and
          abs(position.fY - center.fY) < 26.0:
        return true
  for creature in creatures.creatures:
    if creature.obj != nil and not world.isDestroyed(creature.obj):
      let position = creature.obj.getWorldPosition()
      if abs(position.fX - center.fX) < 24.0 and
          abs(position.fY - center.fY) < 24.0:
        return true
  result = false

proc growable(x, y: int): bool =
  ## Can the slime grow into this cell? Space or sand, never a structural
  ## block (brick, steel, amoeba) and never a cell with an entity in it.
  if x <= 0 or x >= world.worldW - 1 or y <= 0 or y >= world.worldH - 1:
    return false
  if world.blockKindAt(x, y) != cbNone:
    return false
  if entityAt(x, y):
    return false
  result = true

proc convertAll(cells: seq[tuple[x, y: int]]; config: string;
                outcome: AmoebaState) =
  ## Converts every amoeba cell into `config` ("Diamond" or "Boulder").
  ## The old bodies are destroyed now (deleted at end of frame) and the
  ## replacements queued for next frame.
  for cell in cells:
    world.clearCell(cell.x, cell.y)
    world.queueCellSpawn(cell.x, cell.y, config)
  lastOutcome = outcome

proc forceTooBig*() =
  ## Test hook: run the "too big" conversion right now, so the
  ## amoeba -> boulder path can be exercised without growing 200 cells.
  let cells = liveCells()
  if cells.len > 0:
    convertAll(cells, "Boulder", asTooBig)

proc forceGrow*(count: int) =
  ## Test hook: spread the amoeba by `count` cells instantly, so a test can
  ## reach the "too big" limit (AmoebaMaxCells) without waiting.
  var added = 0
  var guard = 0
  while added < count and guard < count * 50:
    inc guard
    let cells = liveCells()
    if cells.len == 0:
      break
    let cell = cells[rng.rand(cells.high)]
    let dir = AmoebaDirs[rng.rand(3)]
    let nx = cell.x + dir.x
    let ny = cell.y + dir.y
    if growable(nx, ny):
      world.clearCell(nx, ny)
      world.markAmoebaCell(nx, ny)
      world.queueCellSpawn(nx, ny, "Amoeba")
      inc added

proc tick() =
  ## One amoeba tick: the original ProcessAmoeba sweep.
  let cells = liveCells()
  if cells.len == 0:
    lastOutcome = asGone
    couldGrowLast = true
    cellCountLast = 0
    return
  elapsed += AmoebaTickInterval
  # 1. Too big? Every cell turns into a boulder.
  if cellCountLast >= AmoebaMaxCells:
    convertAll(cells, "Boulder", asTooBig)
    return
  # 2. Enclosed? Every cell turns into a diamond.
  if not couldGrowLast:
    convertAll(cells, "Diamond", asEnclosed)
    return
  # 3. Sweep: note whether anything can still grow, then let each cell
  #    try to spread in one random direction.
  let chance =
    (if elapsed >= AmoebaRampTime: AmoebaGrowChanceFast
     else: AmoebaGrowChanceSlow)
  var canGrowNow = false
  for cell in cells:
    var open = false
    for dir in AmoebaDirs:
      if growable(cell.x + dir.x, cell.y + dir.y):
        open = true
        break
    if open:
      canGrowNow = true
    if rng.rand(1.0) < chance:
      let dir = AmoebaDirs[rng.rand(3)]
      let nx = cell.x + dir.x
      let ny = cell.y + dir.y
      if growable(nx, ny):
        # Take the cell immediately (so the rest of this sweep sees it as
        # amoeba) and queue the slime body for next frame, telling it which
        # cell it grew out of (the growth animation flows in from there).
        world.clearCell(nx, ny)
        world.markAmoebaCell(nx, ny)
        world.queueCellSpawn(nx, ny, "Amoeba", parentX = cell.x,
                             parentY = cell.y)
  lastOutcome = asAlive
  couldGrowLast = canGrowNow
  cellCountLast = cells.len

proc updateAmoeba*(deltaTime: float32) =
  ## Drives the amoeba tick clock.
  tickTimer += deltaTime
  while tickTimer >= AmoebaTickInterval:
    tickTimer -= AmoebaTickInterval
    tick()

proc resetAmoeba*() =
  ## Resets the amoeba state before a cave reload.
  tickTimer = 0.0
  elapsed = 0.0
  couldGrowLast = true
  cellCountLast = 0
  lastOutcome = asGone
