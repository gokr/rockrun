## World management for Rockrun: level parsing, spawning, digging,
## collecting, and destruction of ORX objects with physics bodies.
##
## Sand uses two-tier subdivision: caves start as 32px blocks (seamless
## Repeat 4x4 texture), and blocks near the player are swapped for
## sixteen 8px grains (`SubGrid = 4`) - invisible visually, but much
## cheaper than keeping the whole cave fine-grained.
import sets
import std/[math, strutils]
import norx
import game

type
  LevelDef* = object
    ## Parsed level data before instantiation.
    name*: string
    needed*: int
    timeLimit*: float32
    rows*: seq[string]

  SandCell* = object
    ## One 32px cave cell either holding a big block or sixteen refined
    ## 8px grains (4x4 subdivision).
    big*: ptr orxOBJECT
    refined*: bool
    center*: orxVECTOR

  CellBlockKind* = enum
    cbNone ## nothing structural in the cell (may hold gems, rocks, ...)
    cbSand ## sand block or refined grains (see sandCells)
    cbBrick ## brick wall: solid, wrecked by a creature blast
    cbSteel ## steel wall: solid and immune to blasts
    cbAmoeba ## live amoeba cell (see amoeba.nim)

  CellBlock* = object
    ## What structurally occupies a cell. Sand lives in `sandCells` as
    ## well (two-tier subdivision); the other kinds are plain solid
    ## blocks and are only known here.
    kind*: CellBlockKind
    obj*: ptr orxOBJECT

  PlantedBomb* = object
    ## A bomb a player put down: the world object, the cell, who owns it
    ## and the fuse left. Bombs are the only player-placed hazard.
    obj*: ptr orxOBJECT
    x*, y*: int
    owner*: int ## player slot that planted it
    fuse*: float32 ## seconds left

  Player* = object
    ## One hero: physics object, spawn point and per-player state.
    ## Single-player runs use players[0]; the multiplayer fields
    ## (lives/down/respawn) are wired up by the game modes in later
    ## phases.
    obj*: ptr orxOBJECT
    index*: int
    inputSet*: string
    character*: int ## chosen miner (0 Finn, 1 Gus, 2 Ruby, 3 Ottoe)
    spawnX*, spawnY*: int
    lives*: int
    deathReason*: string
    respawnTimer*: float32
    invulnTimer*: float32
    currentAnim*: string
    digAnimTimer*: float32
    facing*: int ## -1 left, 1 right
    digFlip*: bool
    down*: bool ## out of lives for the run (spectating)

const
  ## Sub-grid size per cell (4x4) and block size in pixels.
  SubGrid* = 4
  SubBlock* = CellSize / SubGrid.float32
  ## Safety cap on queued cell spawns per frame (blast + amoeba growth).
  MaxPendingSpawns = 512

proc computeSubOffsets(): array[SubGrid * SubGrid, tuple[x, y: float32]]
    {.compileTime.} =
  ## Sub-block center offsets inside a 32px cell, row-major.
  for i in 0 ..< SubGrid * SubGrid:
    let col = i mod SubGrid
    let row = i div SubGrid
    result[i] = (
      x: (-SubBlock * (SubGrid.float32 - 1.0'f32) * 0.5'f32) +
         col.float32 * SubBlock,
      y: (-SubBlock * (SubGrid.float32 - 1.0'f32) * 0.5'f32) +
         row.float32 * SubBlock)

const SubOffsets* = computeSubOffsets()

var
  worldW*, worldH*: int
  worldMinX*, worldMaxX*, worldMinY*, worldMaxY*: float32
  sandCells*: seq[SandCell]
  fineGrains*: seq[ptr orxOBJECT]
  ## Every live 8px sand grain, in one flat list - the single source of
  ## truth for digging, so it never holds stale pointers.
  grainCounts*: seq[int]
  ## Per-cell live grain counts (creature steering hint).
  blocks*: seq[CellBlock]
  ## Per-cell structural occupancy (see CellBlockKind).
  wallObjects: seq[ptr orxOBJECT]
  pendingCreatures*: seq[tuple[config: string, x, y: int]]
  pendingAmoeba*: seq[tuple[x, y: int]]
  ## Amoeba cells from the level that still need placing: the slime can
  ## only spread into cells that are truly free, which is only true once
  ## the whole level (boulders, gems, heroes) exists.
  players*: seq[Player]
  exitObject*: ptr orxOBJECT
  boulders*: seq[ptr orxOBJECT]
  gems*: seq[ptr orxOBJECT]
  bombsPicked*: seq[ptr orxOBJECT] ## collectible bombs still lying around
  plantedBombs*: seq[PlantedBomb]
  dirts*: seq[ptr orxOBJECT]
  playerSpawns*: seq[tuple[x, y: int]]

var
  destroyedObjects: HashSet[pointer]
  pendingDeletes: seq[ptr orxOBJECT]
  dugThisFrame*: int
  ## Number of fine sand blocks actually dug out during the current frame
  ## (reset by the caller; used to trigger the dig animation).
  digDustFlip = false
  ## Alternates so dust bursts appear on ~50% of dug blocks.
  pendingSpawns: seq[tuple[x, y: int, config: string, parentX, parentY: int]]
  lastGrowFx: ptr orxOBJECT
  lastGrowAngle: float32

proc playerObj*(): ptr orxOBJECT =
  ## The first hero's physics object (single-player semantics), nil when
  ## no hero exists.
  if players.len > 0:
    players[0].obj
  else:
    nil

proc playerOf*(gameObject: ptr orxOBJECT): int =
  ## Index of the player owning `gameObject`, -1 when it is no hero.
  result = -1
  for index, hero in players:
    if hero.obj == gameObject:
      return index

proc levelSection(index: int): string = "Level" & $(index + 1)

proc readLevel*(index: int; level: var LevelDef): bool =
  ## Reads a level definition from config without spawning anything.
  let section = levelSection(index)
  if not hasSection(section.cstring):
    echo "Missing config section [", section, "]"
    return false
  if pushSection(section).isFailure:
    return false
  defer:
    discard popSection()

  level = LevelDef()
  level.name = $getString("Name")
  level.needed = getS32("NeededDiamonds").int
  level.timeLimit = getFloat("TimeLimit")

  let rowCount = getS32("RowCount").int
  for rowIndex in 0 ..< rowCount:
    level.rows.add($getString("Row" & $rowIndex))
  if level.rows.len == 0:
    echo "Level ", section, " has no rows"
    return false

  let width = level.rows[0].len
  for i, row in level.rows:
    if row.len != width:
      echo "Level ", section, " row ", i, " has width ", row.len,
           " instead of ", width
      return false
  result = true

const
  ## Render Z for entities that must draw above the sand lattice (the big
  ## boulders spill into neighbor cells and would otherwise be covered).
  BoulderZ* = 0.5'f32
  BombZ* = 0.5'f32
  GemZ* = 0.5'f32
  CreatureZ* = 0.5'f32
  ExitZ* = 0.4'f32
  PlayerZ* = 0.6'f32

proc cellWorld*(x, y: int): orxVECTOR =
  ## World position of the center of a cell; the cave is centered at 0,0.
  newVector(worldMinX + (x.float32 + 0.5'f32) * CellSize,
            worldMinY + (y.float32 + 0.5'f32) * CellSize, 0.0)

proc cellOf*(position: orxVECTOR): tuple[x, y: int] =
  ## Cave cell coordinates containing a world position.
  result = (int((position.fX - worldMinX) / CellSize),
            int((position.fY - worldMinY) / CellSize))

proc cellIndex(x, y: int): int = y * worldW + x

proc objectKind*(gameObject: ptr orxOBJECT): string =
  ## Config section the object was created from.
  if gameObject == nil:
    return ""
  $getName(gameObject)

proc structureValid(gameObject: ptr orxOBJECT): bool =
  ## Cheap validity check on an ORX object pointer: its structure GUID
  ## must still identify a live structure (freed memory gets reused with
  ## the deleted magic tag or another structure id).
  if gameObject == nil:
    return false
  let guid = cast[ptr orxSTRUCTURE](gameObject).u64GUID
  result = (guid and STRUCTURE_GUID_MASK_STRUCTURE_ID) <
      STRUCTURE_ID_NUMBER.uint64 and
      guid != STRUCTURE_GUID_MAGIC_TAG_DELETED

proc removeTracked(gameObject: ptr orxOBJECT) =
  ## Drops an object from every tracking list. Wall-like blocks (brick,
  ## steel, amoeba) live in wallObjects and ARE destroyed during play
  ## now (blasts wreck bricks and amoeba), so they must be untracked here
  ## too - a stale pointer would crash the next level teardown.
  for tracking in [addr world.boulders, addr world.gems, addr world.dirts,
                   addr wallObjects]:
    let index = tracking[].find(gameObject)
    if index >= 0:
      tracking[].delete(index)

proc destroyObject*(gameObject: ptr orxOBJECT) =
  ## Marks an object destroyed: untracked immediately, removed from the
  ## physics world at end of frame. The actual `objectDelete` is deferred
  ## so addresses of freshly created objects can never alias objects
  ## destroyed earlier in the same frame (pointer-reuse false positives
  ## on the tombstone set).
  if gameObject == nil:
    return
  if not structureValid(gameObject):
    # A stale pointer reached the teardown path. Log the offender and
    # scrub it from tracking lists instead of crashing ORX.
    var where = ""
    if world.boulders.find(gameObject) >= 0:
      where.add(" boulders")
    if world.gems.find(gameObject) >= 0:
      where.add(" gems")
    if world.dirts.find(gameObject) >= 0:
      where.add(" dirts")
    if wallObjects.find(gameObject) >= 0:
      where.add(" walls")
    echo "Stale ORX object ", cast[uint](gameObject), " in:", where
    removeTracked(gameObject)
    return
  if cast[pointer](gameObject) in destroyedObjects:
    return
  removeTracked(gameObject)
  destroyedObjects.incl(cast[pointer](gameObject))
  pendingDeletes.add(gameObject)

proc flushDestroyed*() =
  ## End-of-frame: deletes objects marked during the frame and clears the
  ## tombstone set. Called once per frame, after the contact queue has
  ## been drained and game logic has run.
  for gameObject in pendingDeletes:
    discard objectDelete(gameObject)
  pendingDeletes.setLen(0)
  destroyedObjects.clear()

proc isDestroyed*(gameObject: ptr orxOBJECT): bool =
  ## Has this object been destroyed during the current frame? Protects
  ## contact handling from dereferencing freed ORX objects. Also returns
  ## true for structurally invalid pointers (freed or reused memory).
  result = gameObject == nil or cast[pointer](gameObject) in destroyedObjects or
           not structureValid(gameObject)

var burstSink*: proc(config: string; x, y: float32; count: int) {.closure.}
  ## Installed by net.nim while hosting: every particle burst the host's
  ## authoritative simulation spawns is forwarded to the clients, because a
  ## client runs no contacts/creatures code of its own and would otherwise
  ## never see a single puff.

var soundEnabled* = true
  ## False with --no-sound: every sound effect and the music are skipped.
  ## The AudioSource object is still created (cheap) so nothing has to cope
  ## with a nil object; the sound requests simply never happen.

proc playSound*(gameObject: ptr orxOBJECT; config: string) =
  ## Plays a one-shot sound effect on an object. The single entry point for
  ## SFX so --no-sound can silence the whole game in one place.
  if not soundEnabled or gameObject == nil:
    return
  discard gameObject.addSound(config)

proc spawnBurstLocal*(configName: string; position: orxVECTOR; count: int) =
  ## Creates the particles without reporting them (used by the client when
  ## it replays a burst from the host).
  for _ in 0 ..< count:
    let puff = objectCreateFromConfig(configName)
    if puff != nil:
      discard puff.setPosition(position)

proc spawnBurst*(configName: string; position: orxVECTOR; count = 3) =
  ## Spawns a few short-lived particles.
  spawnBurstLocal(configName, position, count)
  if burstSink != nil:
    burstSink(configName, position.fX, position.fY, count)

proc killPlayer*(index: int; reason: string): bool =
  ## Applies a death to one hero: loses a life, respawns at the spawn
  ## cell after a short delay with invulnerability; at zero lives the
  ## hero is out of the run (spectating). Returns true when the death
  ## was actually applied (false while invulnerable or already dying).
  if index < 0 or index >= players.len:
    return false
  var hero = addr players[index]
  if hero.obj == nil or hero.down or hero.respawnTimer > 0.0 or
      hero.invulnTimer > 0.0:
    return false
  result = true
  dec hero.lives
  hero.deathReason = reason
  gs.runLives[index] = hero.lives
  gs.shake = 9.0
  gs.hudDirty = true
  if hero.lives > 0:
    hero.respawnTimer = DyingTime
    hero.invulnTimer = InvulnTime
    playSound(hero.obj, "LoseSound")
  else:
    hero.down = true
    gs.runDown[index] = true
    playSound(hero.obj, "LoseSound")
    destroyObject(hero.obj)
    hero.obj = nil

proc cellBlocked*(x, y: int): bool =
  ## True when a cell is structurally solid: wall, brick, steel, amoeba,
  ## big sand block, or live refined grains.
  if x < 0 or x >= worldW or y < 0 or y >= worldH:
    return true
  let index = cellIndex(x, y)
  blocks[index].kind != cbNone or sandCells[index].big != nil or
    grainCounts[index] > 0

proc blockKindAt*(x, y: int): CellBlockKind =
  ## What structurally occupies a cell; out of bounds counts as steel.
  if x < 0 or x >= worldW or y < 0 or y >= worldH:
    return cbSteel
  blocks[cellIndex(x, y)].kind

proc heroCellBlocked*(x, y: int): bool =
  ## True when a hero cannot enter the cell: brick, steel or amoeba. Sand is
  ## diggable, and gems/boulders/creatures are movable by physics, so those
  ## do not block - only the static lattice does.
  ##
  ## The client's prediction uses this to avoid walking into a wall the host
  ## would not let the hero enter (the client has no physics, so without it
  ## the predicted hero would slide into the wall and snap back a round trip
  ## later).
  let kind = blockKindAt(x, y)
  kind in {cbBrick, cbSteel, cbAmoeba}

proc clearNonSandBlock(x, y: int) =
  ## Removes a brick/steel/amoeba block: destroys its object and marks
  ## the cell free.
  let index = cellIndex(x, y)
  let gameObject = blocks[index].obj
  blocks[index] = CellBlock()
  if gameObject != nil:
    destroyObject(gameObject)

proc queueCellSpawn*(x, y: int; config: string;
                     parentX = -1; parentY = -1) =
  ## Queues an object to be created in a cell on the NEXT frame. Used when
  ## a cell's old occupant is destroyed in the same tick: the old body is
  ## only deleted at end of frame (see destroyObject), and spawning the
  ## replacement immediately would leave two bodies overlapping and get
  ## the new object flung away by the solver.
  ##
  ## `parentX/parentY` is the cell the slime grew out of, when there is
  ## one: the growth animation flows in from that side instead of popping
  ## in from nowhere.
  if pendingSpawns.len < MaxPendingSpawns:
    pendingSpawns.add((x: x, y: y, config: config,
                       parentX: parentX, parentY: parentY))

proc pendingSpawnCount*(): int =
  ## How many cell objects are queued for next frame (tests / diagnostics).
  pendingSpawns.len

proc growAngle(dx, dy: float32): float32 =
  ## Rotation that makes the amoeba grow strip sweep in from the parent
  ## cell (the strip is drawn as "parent on the left", growing towards its
  ## own +x). ORX rotates clockwise on screen with +y down, so the tangent
  ## is atan2(dy, dx) in these axes: 0 = grew from the left, half a turn =
  ## from the right, +halfPi = from above, -halfPi = from below.
  let halfPi = math.PI.float32 * 0.5'f32
  if dx > 0.5'f32: 0.0'f32
  elif dx < -0.5'f32: halfPi * 2.0'f32
  elif dy > 0.5'f32: halfPi
  elif dy < -0.5'f32: -halfPi
  else: 0.0'f32

proc flushPendingSpawns*() =
  ## Creates the objects queued last frame. Call once per frame before
  ## the game logic runs (and after the previous frame's deletions).
  for spawn in pendingSpawns:
    let position = cellWorld(spawn.x, spawn.y)
    if spawn.config == "Amoeba":
      let slime = objectCreateFromConfig("Amoeba")
      if slime != nil:
        discard slime.setPosition(position)
        blocks[cellIndex(spawn.x, spawn.y)] =
          CellBlock(kind: cbAmoeba, obj: slime)
        wallObjects.add(slime)
        # The growth animation plays ON THE CELL ITSELF: a blob flows in
        # from the cell the slime came from (the strip is drawn with the
        # parent on the left, so the object is rotated to the actual growth
        # direction), then links to the looping Pulse. An overlay on top of
        # an already-full slime cell was invisible - the same green square
        # was drawn straight over the sweep.
        if spawn.parentX >= 0:
          let dx = (spawn.x - spawn.parentX).float32
          let dy = (spawn.y - spawn.parentY).float32
          # Screen coords: +y is down and ORX rotation is clockwise. The
          # strip grows from its LEFT edge, so 0 = came from the left,
          # half a turn = from the right, -halfPi = from above, +halfPi =
          # from below.
          let angle = growAngle(dx, dy)
          discard slime.setRotation(angle)
          discard slime.setCurrentAnim("Grow".cstring)
          lastGrowFx = slime
          lastGrowAngle = angle
    elif spawn.config == "Diamond":
      let gem = objectCreateFromConfig("Diamond")
      if gem != nil:
        discard gem.setPosition(newVector(position.fX, position.fY, GemZ))
        discard gem.addFX("SparkleFX")
        gems.add(gem)
    elif spawn.config == "Boulder":
      let boulder = objectCreateFromConfig("Boulder")
      if boulder != nil:
        discard boulder.setPosition(newVector(position.fX, position.fY,
                                              BoulderZ))
        boulders.add(boulder)
  pendingSpawns.setLen(0)

proc bodyCount*(): int =
  ## Number of static cell bodies alive (walls, steel, dirt, amoeba).
  wallObjects.len

proc lastGrowOverlay*(): tuple[obj: ptr orxOBJECT, angle: float32] =
  ## The most recent amoeba growth overlay and the angle it was given
  ## (tests: the flow-in direction must come from the parent cell).
  (lastGrowFx, lastGrowAngle)

proc clearCell*(x, y: int) =
  ## Removes whatever structurally occupies a cell: a brick/steel/amoeba
  ## block, a big sand block or its refined grains.
  let index = cellIndex(x, y)
  if blocks[index].kind != cbNone:
    clearNonSandBlock(x, y)
  if sandCells[index].big != nil:
    destroyObject(sandCells[index].big)
    sandCells[index].big = nil
  if grainCounts[index] > 0:
    var doomed: seq[ptr orxOBJECT]
    for grain in fineGrains:
      if grain != nil and not isDestroyed(grain):
        let (gx, gy) = cellOf(grain.getWorldPosition())
        if gx == x and gy == y:
          doomed.add(grain)
    for grain in doomed:
      let grainIndex = fineGrains.find(grain)
      if grainIndex >= 0:
        fineGrains.delete(grainIndex)
      destroyObject(grain)
    # Keep the per-cell count in sync: creatures, respawn placement and
    # cellBlocked all read it as the live-grain truth.
    grainCounts[index] = 0

proc markAmoebaCell*(x, y: int) =
  ## Marks a cell as amoeba without creating the body yet (the body is
  ## queued through queueCellSpawn and appears next frame).
  let index = cellIndex(x, y)
  blocks[index] = CellBlock(kind: cbAmoeba, obj: nil)

proc cellHasBody(x, y: int): bool =
  ## True when a dynamic thing sits in the cell: boulder, gem, hero or
  ## creature. Blast replacements are never spawned inside one of those
  ## (overlapping bodies get flung away by the solver).
  if x < 0 or x >= worldW or y < 0 or y >= worldH:
    return true
  let center = cellWorld(x, y)
  for boulder in boulders:
    if not isDestroyed(boulder):
      let p = boulder.getWorldPosition()
      if abs(p.fX - center.fX) < 22.0 and abs(p.fY - center.fY) < 22.0:
        return true
  for gem in gems:
    if not isDestroyed(gem):
      let p = gem.getWorldPosition()
      if abs(p.fX - center.fX) < 22.0 and abs(p.fY - center.fY) < 22.0:
        return true
  for hero in players:
    if hero.obj != nil and not hero.down:
      let p = hero.obj.getWorldPosition()
      if abs(p.fX - center.fX) < 26.0 and abs(p.fY - center.fY) < 26.0:
        return true
  result = false

proc blastArea*(cx, cy: int; toDiamonds: bool;
                radius = 1; hurtHeroes = false): int =
  ## (See below: returns how many amoeba cells the blast caught.)
  ## Classic Boulder Dash creature explosion: every cell around the blast
  ## is wrecked - brick walls, sand and amoeba all go. Steel walls survive
  ## (the original's SetCellPreserveSteelWall). A butterfly's blast leaves
  ## a diamond wherever it is not standing on a boulder, a gem or a hero;
  ## a firefly's leaves empty space.
  ##
  ## Radius 1 is the original 3x3. A firefly's blast is bigger (radius 2,
  ## 5x5) and hurts: heroes in the blast zone die, creatures are blown up
  ## in a chain and boulders are shattered. That is what makes a firefly a
  ## hazard rather than just a rock with a puff of dust.
  ##
  ## Replacements are queued for next frame, once the old bodies are
  ## really gone from the physics world.
  for oy in -radius .. radius:
    for ox in -radius .. radius:
      let x = cx + ox
      let y = cy + oy
      if x < 0 or x >= worldW or y < 0 or y >= worldH:
        continue
      let kind = blocks[cellIndex(x, y)].kind
      if kind == cbSteel:
        continue
      if kind == cbAmoeba:
        inc result
      let occupied = cellHasBody(x, y)
      clearCell(x, y)
      if toDiamonds and not occupied:
        queueCellSpawn(x, y, "Diamond")

proc placeAmoebaCell*(x, y: int): bool =
  ## Turns a cell into a live amoeba: an empty or sand cell only, and
  ## never on top of a boulder, gem or hero.
  if x <= 0 or x >= worldW - 1 or y <= 0 or y >= worldH - 1:
    return false
  let index = cellIndex(x, y)
  if blocks[index].kind != cbNone:
    return false
  for boulder in boulders:
    if not isDestroyed(boulder):
      let (bx, by) = cellOf(boulder.getWorldPosition())
      if bx == x and by == y:
        return false
  for gem in gems:
    if not isDestroyed(gem):
      let (gx, gy) = cellOf(gem.getWorldPosition())
      if gx == x and gy == y:
        return false
  for hero in players:
    if hero.obj != nil and not hero.down:
      let (px, py) = cellOf(hero.obj.getWorldPosition())
      if px == x and py == y:
        return false
  clearCell(x, y)
  let slime = objectCreateFromConfig("Amoeba")
  if slime == nil:
    return false
  discard slime.setPosition(cellWorld(x, y))
  blocks[index] = CellBlock(kind: cbAmoeba, obj: slime)
  wallObjects.add(slime)
  result = true

proc freeRespawnSpot(index: int): orxVECTOR =
  ## The hero's spawn cell, or the nearest free cell around it when the
  ## spawn is blocked (sand) or occupied by another hero - respawning on
  ## top of a teammate makes the sprites overlap and looks like the
  ## wrong color.
  let hero = players[index]
  var spot = cellWorld(hero.spawnX, hero.spawnY)
  let occupied = proc(x, y: int): bool =
    result = false
    for other in players:
      if other.index == index or other.obj == nil or other.down:
        continue
      let position = other.obj.getWorldPosition()
      if abs(position.fX - cellWorld(x, y).fX) < 24.0 and
          abs(position.fY - cellWorld(x, y).fY) < 24.0:
        return true
  if not occupied(hero.spawnX, hero.spawnY):
    return spot
  # Search in expanding rings around the spawn cell.
  for ring in 1 .. 4:
    for dy in -ring .. ring:
      for dx in -ring .. ring:
        if max(abs(dx), abs(dy)) != ring:
          continue
        let (x, y) = (hero.spawnX + dx, hero.spawnY + dy)
        if cellBlocked(x, y) or occupied(x, y):
          continue
        return cellWorld(x, y)
  spot

proc respawnPlayer*(index: int) =
  ## Teleports a hero back to its spawn cell (invulnerability was granted
  ## when the death happened) and re-applies its config color.
  if index < 0 or index >= players.len:
    return
  let hero = addr players[index]
  if hero.obj == nil or hero.down:
    return
  hero.respawnTimer = 0.0
  let position = freeRespawnSpot(index)
  discard hero.obj.setWorldPosition(
    newVector(position.fX, position.fY, PlayerZ))
  spawnBurst("GemSparkle", position, 3)

proc destroySmallSand*(gameObject: ptr orxOBJECT;
                       digger: ptr orxOBJECT = nil) =
  ## Digs out a fine sand grain: dust, sound and score. The dig sound is
  ## attributed to the digging hero.
  if gameObject == nil or isDestroyed(gameObject):
    return
  var digger = digger
  if digger == nil:
    digger = playerObj()
  let position = gameObject.getWorldPosition()
  # Every other dug grain kicks up dust, so digging isn't a dust storm.
  digDustFlip = not digDustFlip
  if digDustFlip:
    spawnBurst("DustPuff", position, 1)
  # Unlink from the flat list and the cell counter.
  let index = fineGrains.find(gameObject)
  if index >= 0:
    fineGrains.delete(index)
  let (cx, cy) = cellOf(position)
  if cx >= 0 and cx < worldW and cy >= 0 and cy < worldH:
    let countIndex = cellIndex(cx, cy)
    if grainCounts[countIndex] > 0:
      dec grainCounts[countIndex]
  if digger != nil and gs.worldClockTime - gs.lastDig >= 0.11'f32:
    gs.lastDig = gs.worldClockTime
    playSound(digger, "DigSound")
  destroyObject(gameObject)
  gs.dirtDug += 1
  dugThisFrame += 1
  gs.hudDirty = true

proc refineSand*(gameObject: ptr orxOBJECT) =
  ## Replaces a 32px sand block by sixteen fine grains at the same spot.
  if gameObject == nil:
    return
  let (cx, cy) = cellOf(gameObject.getWorldPosition())
  if cx < 0 or cx >= worldW or cy < 0 or cy >= worldH:
    return
  var cell = addr sandCells[cellIndex(cx, cy)]
  if cell.refined or cell.big != gameObject:
    return
  let center = cellWorld(cx, cy)
  destroyObject(cell.big)
  cell.big = nil
  for offset in SubOffsets:
    let sub = objectCreateFromConfig("SandFine")
    if sub != nil:
      discard sub.setPosition(
        newVector(center.fX + offset.x, center.fY + offset.y, 0.0))
      fineGrains.add(sub)
      inc grainCounts[cellIndex(cx, cy)]
  cell.refined = true

proc digSand*(gameObject: ptr orxOBJECT; digger: ptr orxOBJECT = nil) =
  ## Contact-triggered digging: refine big blocks, destroy fine ones.
  case objectKind(gameObject)
  of "Sand32": refineSand(gameObject)
  of "SandFine": destroySmallSand(gameObject, digger)
  else: discard

proc digAround*(origin: orxVECTOR; dirX, dirY: float32;
                digger: ptr orxOBJECT = nil) =
  ## Digs/refines sand immediately ahead of the player's movement.
  ## Fine grains in the dig path are removed (using their live position);
  ## 32px blocks are swapped for grains first. Only cells near the player
  ## are considered (windowed for speed).
  let (playerCellX, playerCellY) = cellOf(origin)
  # Fine grains near the player (snapshot: digging mutates fineGrains)
  var nearGrains: seq[ptr orxOBJECT]
  for grain in fineGrains:
    if grain == nil or isDestroyed(grain):
      continue
    let position = grain.getWorldPosition()
    if abs(position.fX - origin.fX) < 100.0 and
        abs(position.fY - origin.fY) < 100.0:
      nearGrains.add(grain)
  for grain in nearGrains:
    if isDestroyed(grain):
      continue
    let position = grain.getWorldPosition()
    let dx = position.fX - origin.fX
    let dy = position.fY - origin.fY
    let horizontal = dirX != 0.0 and dx * dirX > 0.0 and
                     abs(dx) < 33.0 and abs(dy) < 17.0
    let vertical = dirY != 0.0 and dy * dirY > 0.0 and
                   abs(dx) < 17.0 and abs(dy) < 33.0
    if horizontal or vertical:
      destroySmallSand(grain)

  for cy in max(0, playerCellY - 2) .. min(worldH - 1, playerCellY + 2):
    for cx in max(0, playerCellX - 2) .. min(worldW - 1, playerCellX + 2):
      var cell = addr sandCells[cellIndex(cx, cy)]
      if cell.big != nil:
        let dx = cell.center.fX - origin.fX
        let dy = cell.center.fY - origin.fY
        let near = (dirX != 0.0 and abs(dx) < 33.0 and abs(dy) < 24.0) or
                   (dirY != 0.0 and abs(dx) < 24.0 and abs(dy) < 33.0)
        if near:
          refineSand(cell.big)

proc collectGem*(gem: ptr orxOBJECT; collector: ptr orxOBJECT = nil) =
  ## Picks up a diamond: score, sparkle, and exit bookkeeping. The
  ## collect sound/flash are attributed to the touching hero.
  if world.gems.find(gem) < 0:
    when defined(debugContacts):
      echo "COLLECT skip: gem not tracked"
    return
  when defined(debugContacts):
    echo "COLLECT gem at ", gem.getWorldPosition().fX, ",",
         gem.getWorldPosition().fY
  let position = gem.getWorldPosition()
  spawnBurst("GemSparkle", position, 3)
  var collector = collector
  if collector == nil:
    collector = playerObj()
  if collector != nil:
    playSound(collector, "CollectSound")
    discard collector.addFX("CollectFlash")
  destroyObject(gem)
  gs.collected += 1
  addScore(gs.diamondScore)
  gs.hudDirty = true

proc collectBomb*(bomb: ptr orxOBJECT; collector: ptr orxOBJECT = nil) =
  ## Picks up a bomb: it goes into the collector's pocket (or player 0's
  ## when no hero is given), with a sparkle and the collect sound.
  if bombsPicked.find(bomb) < 0:
    return
  let position = bomb.getWorldPosition()
  spawnBurst("GemSparkle", position, 3)
  var collector = collector
  if collector == nil:
    collector = playerObj()
  if collector != nil:
    playSound(collector, "CollectSound")
    discard collector.addFX("CollectFlash")
  let slot = if collector != nil: playerOf(collector) else: 0
  if slot >= 0 and slot < 4:
    gs.bombs[slot] += 1
  destroyObject(bomb)
  gs.hudDirty = true

proc plantBomb*(slot: int): bool =
  ## Drops one of the slot's bombs in the hero's own cell. Returns false
  ## when the hero has none (or is dead). The blast is the same 5x5 as a
  ## firefly's, but it also hurts heroes - the player chooses when and
  ## where, so the danger is theirs.
  if slot < 0 or slot >= 4 or slot >= players.len:
    return false
  if gs.bombs[slot] <= 0:
    return false
  let hero = players[slot]
  if hero.obj == nil or hero.down or hero.respawnTimer > 0.0:
    return false
  let (cx, cy) = cellOf(hero.obj.getWorldPosition())
  # One bomb per cell: a second place would be invisible under the first.
  for planted in plantedBombs:
    if planted.x == cx and planted.y == cy:
      return false
  let position = cellWorld(cx, cy)
  let bomb = objectCreateFromConfig("Bomb")
  if bomb == nil:
    return false
  discard bomb.setPosition(newVector(position.fX, position.fY, BombZ))
  plantedBombs.add(PlantedBomb(obj: bomb, x: cx, y: cy, owner: slot,
                               fuse: gs.bombFuse))
  dec gs.bombs[slot]
  gs.hudDirty = true
  result = true

proc detonateBomb(planted: PlantedBomb) =
  ## The fuse ran out: 5x5 blast, hurting heroes and shattering boulders -
  ## the same rules as a firefly, with a bigger bouquet.
  let position = planted.obj.getWorldPosition()
  spawnBurst("DustPuff", position, 12)
  spawnBurst("Explosion", position, 8)
  let hero = playerObj()
  if hero != nil:
    playSound(hero, "ExplodeSound")
  gs.shake = max(gs.shake, 10.0'f32)
  discard blastArea(planted.x, planted.y, toDiamonds = false,
                    radius = gs.bombRadius, hurtHeroes = true)
  # Heroes and creatures in the blast die; boulders shatter.
  let radius = gs.bombRadius.float32 * CellSize
  for h in players:
    if h.obj == nil or h.down or h.invulnTimer > 0.0:
      continue
    let hp = h.obj.getWorldPosition()
    if abs(hp.fX - position.fX) <= radius and
        abs(hp.fY - position.fY) <= radius:
      discard killPlayer(h.index, "Caught in a bomb blast")
  let snapshot = boulders
  for boulder in snapshot:
    if boulder == nil or isDestroyed(boulder):
      continue
    let bp = boulder.getWorldPosition()
    if abs(bp.fX - position.fX) <= radius and
        abs(bp.fY - position.fY) <= radius:
      destroyObject(boulder)
  destroyObject(planted.obj)
  gs.hudDirty = true

proc updateBombs*(deltaTime: float32) =
  ## Ages every planted bomb's fuse and detonates the ones that ran out.
  ## Called once per frame while playing.
  if plantedBombs.len == 0:
    return
  var remaining: seq[PlantedBomb]
  var boom: seq[PlantedBomb]
  for planted in plantedBombs:
    var p = planted
    p.fuse -= deltaTime
    if p.fuse <= 0.0'f32:
      boom.add(p)
    else:
      remaining.add(p)
  plantedBombs = remaining
  for p in boom:
    detonateBomb(p)

proc openExit*() =
  if gs.exitOpen or exitObject == nil:
    return
  gs.exitOpen = true
  discard exitObject.addFX("ExitOpenFX")
  let hero = playerObj()
  if hero != nil:
    playSound(hero, "ExitOpenSound")

proc spawnBoulderAt*(cx, cy: int; config = "Boulder"): ptr orxOBJECT =
  ## Spawns an extra boulder (also used by the startup test).
  result = objectCreateFromConfig(config)
  if result != nil:
    discard result.setPosition(cellWorld(cx, cy))
    world.boulders.add(result)

proc clearWorld*() =
  ## Deletes every spawned object. The concatenated copy is deduplicated
  ## (a pointer could live in several tracking lists) because destruction
  ## removes objects from these very sequences.
  var pass = newSeqOfCap[ptr orxOBJECT](
    boulders.len + gems.len + dirts.len + wallObjects.len)
  var seen = initHashSet[pointer]()
  for batch in [boulders, gems, dirts, wallObjects]:
    for gameObject in batch:
      if cast[pointer](gameObject) in seen:
        continue
      seen.incl(cast[pointer](gameObject))
      pass.add(gameObject)
  for gameObject in pass:
    destroyObject(gameObject)
  # Fine grains aren't in the teardown lists - destroy them explicitly
  # so no bodies leak into the next cave.
  for grain in fineGrains:
    destroyObject(grain)
  boulders.setLen(0)
  gems.setLen(0)
  dirts.setLen(0)
  fineGrains.setLen(0)
  grainCounts.setLen(0)
  sandCells.setLen(0)
  blocks.setLen(0)
  pendingCreatures.setLen(0)
  pendingAmoeba.setLen(0)
  pendingSpawns.setLen(0)
  destroyObject(exitObject)
  exitObject = nil
  for hero in players:
    destroyObject(hero.obj)
  players.setLen(0)
  playerSpawns.setLen(0)

proc characterConfig(character: int): string =
  ## Object config for a miner character: 0 = Player (Finn), 1..3 =
  ## Player2..4 (Gus, Ruby, Ottoe). Input bindings always come from the
  ## player slot, never from the chosen miner.
  if character <= 0: "Player"
  else: "Player" & $(character + 1)

proc applyCharacter*(index: int): bool =
  ## Swaps the animation set of an already spawned hero to the miner
  ## chosen in `gs.character[index]`. Keeps the physics body, scale,
  ## position and input set untouched (only the sprite strip changes).
  if index < 0 or index >= players.len:
    return false
  var hero = addr players[index]
  if hero.obj == nil:
    return false
  let character = clamp(gs.character[index], 0, 3)
  hero.character = character
  let animSet = animSetCreateFromConfig(characterConfig(character).cstring)
  if animSet == nil:
    echo "Missing animation set for character ", character
    return false
  if setAnimSet(hero.obj, animSet).isFailure:
    echo "Could not apply character ", character, " to player ", index + 1
    return false
  hero.currentAnim = ""
  hero.digAnimTimer = 0.0
  result = true

proc ensurePlayerSlot(index: int) =
  ## Keeps `players` slot-indexed: a network player can join slot 3 while
  ## only slot 0 exists, and every `players[i]` lookup in the game code
  ## assumes index == position. Missing slots hold an empty placeholder
  ## (obj == nil, down == true) that all loops already skip.
  while players.len <= index:
    players.add(Player(index: players.len, obj: nil, inputSet: "",
                       character: players.len, spawnX: -1, spawnY: -1,
                       lives: 0, down: true))

proc hasPlayerSlot*(index: int): bool =
  ## True when a live hero object exists in `index`.
  index >= 0 and index < players.len and players[index].obj != nil and
    not players[index].down

proc spawnPlayerAt*(index: int; character: int;
                     lives: int; down = false): bool =
  ## Instantiates one hero object for player slot `index` at the spawn
  ## point of the same index. Used both for the local run start and for a
  ## hero joining later over the network.
  if index < 0 or index >= 4:
    return false
  if index >= playerSpawns.len:
    echo "Level has ", playerSpawns.len, " spawns for slot ", index + 1
    return false
  ensurePlayerSlot(index)
  if players[index].obj != nil:
    return true ## already spawned
  let spawnPoint = playerSpawns[index]
  let hero = objectCreateFromConfig(characterConfig(character))
  if hero == nil:
    echo "Could not create the player"
    return false
  let position = cellWorld(spawnPoint.x, spawnPoint.y)
  if hero.setPosition(
      newVector(position.fX, position.fY, PlayerZ)).isFailure:
    return false
  players[index] = Player(
    obj: hero,
    index: index,
    inputSet: (if index == 0: "P1" else: "P" & $(index + 1)),
    character: character,
    spawnX: spawnPoint.x,
    spawnY: spawnPoint.y,
    lives: lives,
    down: down)
  result = true

proc appendPlayer*(index: int; character: int; lives: int;
                   down = false): bool =
  ## Adds a player slot that joins after the level was built (network
  ## join). The slot keeps its index so `playerOf`/`gs.runLives` line up.
  result = spawnPlayerAt(index, character, lives, down)

proc spawnPlayers*(): bool =
  ## Instantiates one hero object per joined player (`gs.playerCount`)
  ## using the first spawn points of the level. A dedicated server has no
  ## local player (`gs.playerCount == 0`), so it spawns none: hero objects
  ## are created as clients join (world.appendPlayer).
  if gs.playerCount == 0:
    return true
  if playerSpawns.len < gs.playerCount:
    echo "Level has ", playerSpawns.len, " spawns for ",
         gs.playerCount, " players"
    return false
  for index in 0 ..< gs.playerCount:
    if not spawnPlayerAt(index, clamp(gs.character[index], 0, 3),
                         gs.runLives[index], gs.runDown[index]):
      return false
  result = true

proc spawnPendingAmoeba*(): bool =
  ## Places the amoeba cells recorded by level parsing. Called once the
  ## whole level (incl. heroes) exists, so the occupancy checks are
  ## meaningful.
  for spot in pendingAmoeba:
    if not placeAmoebaCell(spot.x, spot.y):
      echo "Could not place amoeba at ", spot.x, ",", spot.y
      return false
  pendingAmoeba.setLen(0)
  result = true

proc buildWorld(level: LevelDef): bool =
  ## Instantiates all level objects from a parsed definition.
  var gemCount = 0
  worldH = level.rows.len
  worldW = level.rows[0].len
  worldMinX = -worldW.float32 * CellSize * 0.5'f32
  worldMaxX = -worldMinX
  worldMinY = -worldH.float32 * CellSize * 0.5'f32
  worldMaxY = -worldMinY
  sandCells = newSeq[SandCell](worldW * worldH)
  grainCounts = newSeq[int](worldW * worldH)
  fineGrains.setLen(0)
  blocks = newSeq[CellBlock](worldW * worldH)

  var playerCount, exitCount = 0
  for y, row in level.rows:
    for x, symbol in row:
      let position = cellWorld(x, y)
      case symbol
      of '#', 'W':
        let configName = (if symbol == 'W': "Steel" else: "Wall")
        let wall = objectCreateFromConfig(configName)
        if wall == nil or wall.setPosition(position).isFailure:
          echo "Could not create a wall at ", x, ",", y
          return false
        wallObjects.add(wall)
        blocks[cellIndex(x, y)] = CellBlock(
          kind: (if symbol == 'W': cbSteel else: cbBrick), obj: wall)
      of '.':
        let sand = objectCreateFromConfig("Sand32")
        if sand == nil or sand.setPosition(position).isFailure:
          echo "Could not create sand at ", x, ",", y
          return false
        dirts.add(sand)
        sandCells[cellIndex(x, y)].big = sand
        sandCells[cellIndex(x, y)].center = position
      of 'o', 'O', 'Q', 'R', 'C':
        let configName =
          (if symbol == 'o': "BoulderSmall"
           elif symbol == 'Q': "BoulderBig"
           elif symbol == 'R': "BoulderHuge"
           elif symbol == 'C': "BoulderCoop"
           else: "Boulder")
        let boulder = objectCreateFromConfig(configName)
        if boulder == nil or
            boulder.setPosition(
              newVector(position.fX, position.fY, BoulderZ)).isFailure:
          echo "Could not create a boulder at ", x, ",", y
          return false
        boulders.add(boulder)
      of 'D':
        let gem = objectCreateFromConfig("Diamond")
        if gem == nil or
            gem.setPosition(
              newVector(position.fX, position.fY, GemZ)).isFailure:
          echo "Could not create a diamond at ", x, ",", y
          return false
        discard gem.addFX("SparkleFX")
        gems.add(gem)
        inc gemCount
      of 'E':
        exitObject = objectCreateFromConfig("Exit")
        if exitObject == nil or
            exitObject.setPosition(
              newVector(position.fX, position.fY, ExitZ)).isFailure:
          echo "Could not create the exit"
          return false
        inc exitCount
      of 'B':
        let bomb = objectCreateFromConfig("Bomb Pickup")
        if bomb == nil or
            bomb.setPosition(
              newVector(position.fX, position.fY, BombZ)).isFailure:
          echo "Could not create a bomb at ", x, ",", y
          return false
        bombsPicked.add(bomb)
      of 'f', 'b':
        pendingCreatures.add((config: (if symbol == 'f': "Firefly"
                                       else: "Butterfly"), x: x, y: y))
      of 'a':
        pendingAmoeba.add((x: x, y: y))
      of '@', '2', '3', '4':
        playerSpawns.add((x: x, y: y))
        inc playerCount
      of ' ':
        discard
      else:
        echo "Unknown level symbol '", symbol, "' at ", x, ",", y
        return false

  if playerCount < 1 or playerCount > 4 or exitCount != 1:
    echo "Levels need 1-4 player spawns and one exit, got ",
         playerCount, " and ", exitCount
    return false
  if gemCount < level.needed:
    echo "Level has not enough diamonds"
    return false

  result = spawnPlayers()
  if result:
    result = spawnPendingAmoeba()

proc loadWorld*(index: int): bool =
  ## Parses and instantiates a level, replacing the current world.
  clearWorld()
  var level: LevelDef
  if not readLevel(index, level):
    return false

  gs.levelName = level.name
  gs.needed = level.needed
  gs.collected = 0
  gs.timeLeft = level.timeLimit
  gs.exitOpen = false
  gs.levelCompleted = false
  # Bomb defaults (the fuse is per-cave state, so a level load resets it).
  gs.bombFuse = BombFuseTime
  gs.bombRadius = BombRadius
  gs.hudDirty = true

  result = buildWorld(level)

proc reachableFrom(level: LevelDef; startX, startY: int): seq[bool] =
  ## Flood fill over cells the player can dig through or walk in: anything
  ## except steel and brick walls. Returns a per-cell mask (row major).
  let
    w = level.rows[0].len
    h = level.rows.len
  result = newSeq[bool](w * h)
  if startX < 0 or startX >= w or startY < 0 or startY >= h:
    return
  var queue: seq[tuple[x, y: int]] = @[(startX, startY)]
  result[startY * w + startX] = true
  var head = 0
  while head < queue.len:
    let (x, y) = queue[head]
    inc head
    for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)]:
      let nx = x + dx
      let ny = y + dy
      if nx < 0 or nx >= w or ny < 0 or ny >= h:
        continue
      let index = ny * w + nx
      if result[index]:
        continue
      let symbol = level.rows[ny][nx]
      if symbol == 'W' or symbol == '#':
        continue
      result[index] = true
      queue.add((nx, ny))

proc validateLevels*(): bool =
  ## Config-only sanity check used by the startup test.
  for i in 0 ..< gs.levelCount:
    var level: LevelDef
    if not readLevel(i, level):
      echo "Startup check failed: reading level ", i + 1
      return false

    var
      spawnCount, exits, gemCount = 0
      spawnX = -1
      spawnY = -1
    for y, row in level.rows:
      for x, symbol in row:
        case symbol
        of '@', '2', '3', '4':
          inc spawnCount
          if spawnX < 0:
            spawnX = x
            spawnY = y
        of 'E': inc exits
        of 'D': inc gemCount
        of 'B': discard
        of ' ', '#', 'W', '.', 'o', 'O', 'Q', 'R', 'C', 'a': discard
        of 'f', 'b':
          # Creatures must live in open space. A creature inside dirt is
          # invisible until the player digs it up, and then kills on the
          # spot - never what a level is meant to feel like.
          var openNeighbour = false
          for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)]:
            let nx = x + dx
            let ny = y + dy
            if nx >= 0 and nx < row.len and ny >= 0 and ny < level.rows.len:
              if level.rows[ny][nx] == ' ':
                openNeighbour = true
          if not openNeighbour:
            echo "Startup check failed: creature walled in (no open ",
                 "neighbour) at ", x, ",", y, " in level ", i + 1
            return false
        else:
          echo "Startup check failed: unknown symbol '", symbol,
               "' in level ", i + 1
          return false
    if spawnCount < 1 or spawnCount > 4 or exits != 1 or
        gemCount < level.needed:
      echo "Startup check failed: invalid counts in level ", i + 1
      return false

    # Every gem, the exit and every creature must be reachable from the
    # first spawn: a cave walled off by steel or brick can never be won,
    # and a generated map must not silently seal a pocket off.
    let
      w = level.rows[0].len
      reach = reachableFrom(level, spawnX, spawnY)
    for y, row in level.rows:
      for x, symbol in row:
        if symbol in {'D', 'E', 'f', 'b', 'a'}:
          if not reach[y * w + x]:
            echo "Startup check failed: '", symbol, "' at ", x, ",", y,
                 " is walled off from the spawn in level ", i + 1
            return false
  result = true

# ---------------------------------------------------------------------------
# Network-side helpers (net.nim): terrain snapshot, position access, cell
# ownership. Everything here works on the same model as local play.
# ---------------------------------------------------------------------------

const
  TerrainEmpty* = 0'u32 ## nothing structural
  TerrainSandBlock* = 1'u32 ## one 32px sand block
  TerrainBrick* = 2'u32
  TerrainSteel* = 3'u32
  TerrainAmoeba* = 4'u32
  ## Refined sand carries the *bitmask* of its 16 sub-cells (4x4), not
  ## just a count: the host digs specific grains, so the client has to
  ## remove the same ones. A count made the client delete an arbitrary
  ## subset (its last entries, i.e. bottom-up), which looks like dirt
  ## sliding away upwards instead of vanishing in place.
  ##
  ## The marker lives at bit 16, *above* the 16 mask bits. It used to be
  ## 0x100, which collides with grain slot 8 (1 shl 8) - a full cell then
  ## encoded as 0xFFFF and decoded as "15 grains", losing one grain per
  ## refined cell and hiding the loss from the diff (same value on both
  ## sides).
  TerrainGrainBit* = 0x10000'u32
  ## Low 16 bits hold the grain mask when TerrainGrainBit is set.
  TerrainMaskBits = 0xFFFF'u32

proc grainMask*(x, y: int): uint16 =
  ## Bits of the 16 sub-cells that currently hold a fine grain.
  if x < 0 or x >= worldW or y < 0 or y >= worldH:
    return 0
  if grainCounts[cellIndex(x, y)] == 0:
    return 0
  let center = cellWorld(x, y)
  for grain in fineGrains:
    if grain == nil or isDestroyed(grain):
      continue
    let p = grain.getWorldPosition()
    if abs(p.fX - center.fX) > CellSize * 0.5 or
        abs(p.fY - center.fY) > CellSize * 0.5:
      continue
    for i, offset in SubOffsets:
      if abs(p.fX - (center.fX + offset.x)) < 1.0 and
          abs(p.fY - (center.fY + offset.y)) < 1.0:
        result = result or (1'u16 shl i)
        break

proc terrainGrid*(): seq[uint32] =
  ## Compact cell classification for the network, one 16-bit code per
  ## cell. Refined sand reports exactly which of its 16 grains remain.
  result = newSeq[uint32](worldW * worldH)
  for y in 0 ..< worldH:
    for x in 0 ..< worldW:
      let index = cellIndex(x, y)
      let code =
        if blocks[index].kind == cbBrick: TerrainBrick
        elif blocks[index].kind == cbSteel: TerrainSteel
        elif blocks[index].kind == cbAmoeba: TerrainAmoeba
        elif grainCounts[index] > 0:
          TerrainGrainBit or grainMask(x, y)
        elif sandCells[index].big != nil or blocks[index].kind == cbSand:
          TerrainSandBlock
        else: TerrainEmpty
      result[index] = code

proc setCellGrainMask*(x, y: int; want: uint16) =
  ## Client: makes a cell hold exactly the grains named by `want` -
  ## removing the ones the host removed and re-creating the ones it kept.
  ## The sub-cell position is what makes a half-dug cell look right.
  if x < 0 or x >= worldW or y < 0 or y >= worldH:
    return
  let index = cellIndex(x, y)
  if sandCells[index].big != nil:
    # Unrefined on the client: expand to 16 grains first, then trim.
    refineSand(sandCells[index].big)
  var have = grainMask(x, y)
  if have == want:
    return
  let center = cellWorld(x, y)
  # Remove grains whose bit is clear in `want`.
  var doomed: seq[ptr orxOBJECT]
  for grain in fineGrains:
    if grain == nil or isDestroyed(grain):
      continue
    let p = grain.getWorldPosition()
    if abs(p.fX - center.fX) > CellSize * 0.5 or
        abs(p.fY - center.fY) > CellSize * 0.5:
      continue
    for i, offset in SubOffsets:
      if abs(p.fX - (center.fX + offset.x)) < 1.0 and
          abs(p.fY - (center.fY + offset.y)) < 1.0:
        if (want and (1'u16 shl i)) == 0:
          doomed.add(grain)
        break
  for grain in doomed:
    let grainIndex = fineGrains.find(grain)
    if grainIndex >= 0:
      fineGrains.delete(grainIndex)
    destroyObject(grain)
    grainCounts[index] = max(0, grainCounts[index] - 1)
  # Create the ones whose bit is set in `want` but missing here.
  for i, offset in SubOffsets:
    if (want and (1'u16 shl i)) == 0 or (have and (1'u16 shl i)) != 0:
      continue
    let sub = objectCreateFromConfig("SandFine")
    if sub == nil:
      break
    discard sub.setPosition(
      newVector(center.fX + offset.x, center.fY + offset.y, 0.0))
    fineGrains.add(sub)
    inc grainCounts[index]

proc applyTerrainCell*(x, y: int; code: uint32; animate = true) =
  ## Makes one structural cell match a network terrain code. Idempotent -
  ## a cell that already has the wanted content is left alone, so applying
  ## a diff twice or re-applying a full grid never churns physics bodies.
  if x < 0 or x >= worldW or y < 0 or y >= worldH:
    return
  let index = cellIndex(x, y)
  if (code and TerrainGrainBit) != 0:
    # Refined sand: exactly these sub-cell grains remain.
    if blocks[index].kind != cbNone:
      clearCell(x, y)
    setCellGrainMask(x, y, uint16(code and TerrainMaskBits))
    return
  case code
  of TerrainEmpty:
    clearCell(x, y)
  of TerrainSandBlock:
    if sandCells[index].big == nil and grainCounts[index] == 0:
      # A refined cell has grains instead of a big block; if the host says
      # sand the big block is enough for the client's picture.
      if blocks[index].kind != cbNone:
        clearCell(x, y)
      let sand = objectCreateFromConfig("Sand32")
      if sand != nil:
        discard sand.setPosition(cellWorld(x, y))
        dirts.add(sand)
        sandCells[index].big = sand
        sandCells[index].center = cellWorld(x, y)
  of TerrainBrick:
    if blocks[index].kind != cbBrick:
      clearCell(x, y)
      let wall = objectCreateFromConfig("Wall")
      if wall != nil:
        discard wall.setPosition(cellWorld(x, y))
        wallObjects.add(wall)
        blocks[index] = CellBlock(kind: cbBrick, obj: wall)
  of TerrainSteel:
    if blocks[index].kind != cbSteel:
      clearCell(x, y)
      let wall = objectCreateFromConfig("Steel")
      if wall != nil:
        discard wall.setPosition(cellWorld(x, y))
        wallObjects.add(wall)
        blocks[index] = CellBlock(kind: cbSteel, obj: wall)
  of TerrainAmoeba:
    if blocks[index].kind != cbAmoeba:
      # The diff carries no parent, so infer it: the slime grew out of a
      # neighbouring amoeba cell. That is enough to play the grow sweep in
      # the right direction on a client too (without it the client just
      # popped the cell in, fully grown).
      var parentX = -1
      var parentY = -1
      for dir in [(1, 0), (-1, 0), (0, 1), (0, -1)]:
        let nx = x + dir[0]
        let ny = y + dir[1]
        if nx >= 0 and nx < worldW and ny >= 0 and ny < worldH and
            blocks[cellIndex(nx, ny)].kind == cbAmoeba:
          parentX = nx
          parentY = ny
          break
      clearCell(x, y)
      if placeAmoebaCell(x, y) and animate and parentX >= 0:
        let slime = blocks[index].obj
        if slime != nil:
          let angle = growAngle((x - parentX).float32, (y - parentY).float32)
          discard slime.setRotation(angle)
          discard slime.setCurrentAnim("Grow".cstring)
  else:
    discard

proc applyTerrainGrid*(grid: openArray[uint32]; width, height: int): bool =
  ## Rebuilds the structural cells from a network terrain grid. Used by a
  ## client that joined mid-run (or after a host resync).
  if width <= 0 or height <= 0 or grid.len != width * height:
    return false
  if width != worldW or height != worldH:
    return false
  for y in 0 ..< worldH:
    for x in 0 ..< worldW:
      applyTerrainCell(x, y, grid[cellIndex(x, y)], animate = false)
  result = true

proc netBoulderKind*(gameObject: ptr orxOBJECT): uint8 =
  ## 0 small, 1 classic, 2 big, 3 huge.
  case objectKind(gameObject)
  of "BoulderSmall": 0'u8
  of "BoulderBig": 2'u8
  of "BoulderHuge": 3'u8
  of "BoulderCoop": 4'u8
  else: 1'u8

proc boulderConfigFor*(kind: uint8): string =
  ## Inverse of netBoulderKind.
  case kind
  of 0'u8: "BoulderSmall"
  of 2'u8: "BoulderBig"
  of 3'u8: "BoulderHuge"
  of 4'u8: "BoulderCoop"
  else: "Boulder"

proc clearDynamicEntities*() =
  ## Drops every *dynamic* entity (boulders, gems, exit) but keeps the
  ## static terrain. Used by a network client after loading a cave: from
  ## then on the host's snapshots own the dynamic entities, so the local
  ## level definition must not leave a duplicate set behind.
  ##
  ## destroyObject removes from these very sequences, so iterate copies
  ## (same reason clearWorld deduplicates through a pass seq).
  let boulderCopy = boulders
  boulders.setLen(0)
  for gameObject in boulderCopy:
    destroyObject(gameObject)
  let gemCopy = gems
  gems.setLen(0)
  for gameObject in gemCopy:
    destroyObject(gameObject)
  destroyObject(exitObject)
  exitObject = nil

proc terrainHash*(): string =
  ## Cheap FNV-1a of the terrain grid: host and client hashes must match
  ## at the same tick if terrain replication is exact.
  var h = 0xcbf29ce484222325'u64
  for code in terrainGrid():
    h = (h xor uint64(code)) * 0x100000001b3'u64
  result = toHex(h, 16)

proc quantiseGrain(v: float32): int16 =
  clamp(round(v * 8.0'f32), low(int16).float32, high(int16).float32).int16

proc liveGrainPositions*(): seq[string] =
  ## Every live fine grain described as "cell:slot" (slot -1 = the grain is
  ## not at any sub-cell position, i.e. the grid cannot see it).
  for grain in fineGrains:
    if grain == nil or isDestroyed(grain):
      continue
    let p = grain.getWorldPosition()
    let (cx, cy) = cellOf(p)
    var slot = -1
    if cx >= 0 and cx < worldW and cy >= 0 and cy < worldH:
      let center = cellWorld(cx, cy)
      for i, offset in SubOffsets:
        if abs(p.fX - (center.fX + offset.x)) < 1.0 and
            abs(p.fY - (center.fY + offset.y)) < 1.0:
          slot = i
          break
    var label = $cx & "," & $cy & ":" & $slot
    if slot < 0:
      label.add("@" & $quantiseGrain(p.fX) & "," & $quantiseGrain(p.fY))
    if cx >= 0 and cx < worldW and cy >= 0 and cy < worldH:
      label.add("cnt=" & $grainCounts[cellIndex(cx, cy)])
    result.add(label)

proc totalGrainCount*(): int =
  ## Live fine-grain count (the client's sand-fidelity diagnostic: grains
  ## must disappear one by one, not whole cells at a time).
  for grain in fineGrains:
    if grain != nil and not isDestroyed(grain):
      inc result

proc maxBoulderAngle*(): int =
  ## Largest absolute boulder rotation in degrees (net rotation diagnostic:
  ## if this stays 0 nothing is rolling and the test proves nothing).
  for boulder in boulders:
    if boulder == nil or isDestroyed(boulder):
      continue
    let a = abs(boulder.getWorldRotation()) * 180.0'f32 / PI
    if a > result.float32:
      result = a.int

proc sandCellCount*(): int =
  ## Number of cells currently holding sand (big block or fine grains) -
  ## the terrain-diff diagnostic: digging must make this shrink.
  for index in 0 ..< blocks.len:
    if sandCells[index].big != nil or grainCounts[index] > 0:
      inc result
