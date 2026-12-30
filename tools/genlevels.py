"""Generate Rockrun level data (levels.ini).

Levels are ASCII maps: '#' brick wall (blast wreckable), 'W' steel wall
(indestructible), '.' dirt, ' ' empty, 'O' boulder, 'D' diamond,
'@'/'2'/'3'/'4' player spawns (P1-P4), 'E' exit, 'f'/'b' firefly/butterfly,
'a' amoeba. Validation guarantees:
  - exact width/height per row
  - 1-4 player spawns and exactly one 'E'
  - spawn cells are clear and nothing may drop on them
  - every boulder/diamond starts supported by something solid below
  - the cave border is steel (nothing can blast through it)
  - amoeba cells have at least one open neighbor to grow into
The output is deterministic (seeded RNG).
"""
import random
import os

WALL, STEEL, DIRT, EMPTY, BOULDER, GEM, START, EXIT = (
    '#', 'W', '.', ' ', 'O', 'D', '@', 'E')
AMOEBA = 'a'
SPAWNS = {'@', '2', '3', '4'}


def make_level(w, h):
    # The border is steel: creatures can blast brick walls away, so a
    # brick border would eventually leak the player out of the cave.
    g = [[STEEL if y in (0, h - 1) or x in (0, w - 1) else DIRT
          for x in range(w)] for y in range(h)]
    return g


def place_creature(g, x, y, symbol, name):
    """Puts a firefly/butterfly on an already carved open cell. Creatures
    are NEVER hidden inside dirt: an organism buried in sand would pop out
    the instant the player digs into it, which is neither fun nor classic
    (the original only ever has creatures in open space)."""
    assert g[y][x] == EMPTY, (name, x, y, f"creature not in open space: {g[y][x]!r}")
    assert any(g[y + dy][x + dx] == EMPTY
               for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1))), \
        (name, x, y, 'creature has no open neighbour')
    g[y][x] = symbol


def place_creature_near(g, x, y, symbol, name):
    """Places a creature on the nearest open cell to (x, y) that keeps a
    horizontally open neighbour (emit() requires one, so the wall-hugging
    steering has a wall to hug from the start). Keeps hand-picked
    coordinates forgiving when a cavern is later reshaped."""
    h, w = len(g), len(g[0])
    for radius in range(0, 14):
        for dy in range(-radius, radius + 1):
            for dx in range(-radius, radius + 1):
                if max(abs(dx), abs(dy)) != radius:
                    continue
                cx, cy = x + dx, y + dy
                if not (1 <= cx < w - 1 and 1 <= cy < h - 1):
                    continue
                if g[cy][cx] != EMPTY:
                    continue
                if not (g[cy][cx - 1] == EMPTY or g[cy][cx + 1] == EMPTY):
                    continue
                g[cy][cx] = symbol
                return (cx, cy)
    raise AssertionError((name, x, y, "no open cell near for creature"))


def place_islands(g, islands):
    """Fills rectangular dirt islands inside already-carved open space so a
    big room is not a bare shell. Cells outside the open area are left
    alone, so islands never punch through walls or corridors."""
    h, w = len(g), len(g[0])
    filled = 0
    for x0, y0, sx, sy in islands:
        for y in range(y0, y0 + sy):
            for x in range(x0, x0 + sx):
                if 1 <= x < w - 1 and 1 <= y < h - 1 and g[y][x] == EMPTY:
                    g[y][x] = DIRT
                    filled += 1
    return filled


def carve(g, x0, y0, x1, y1):
    for y in range(y0, y1 + 1):
        for x in range(x0, x1 + 1):
            g[y][x] = EMPTY


BOULDER_ANY = {'o', 'O', 'Q', 'R', 'C'}
BOMB = 'B'   # collectible bomb: plant with a fuse, 5x5 blast
COOP_BOULDER = 'C'   # 8x density: needs two heroes pushing together


def supported(g, x, y):
    return (g[y + 1][x] in (DIRT, WALL, STEEL, GEM, AMOEBA) or
            g[y + 1][x] in BOULDER_ANY)


def place_brick(g, rng, w, h, count, reserved, bands=None):
    """Places small brick-wall runs inside untouched dirt: solid like a
    wall, but a creature's 3x3 blast wrecks them (unlike steel)."""
    placed = 0
    tries = 0
    while placed < count and tries < 4000:
        tries += 1
        x = rng.randrange(3, w - 7)
        y = rng.randrange(3, h - 4)
        length = rng.choice((3, 4, 5))
        cells = [(x + dx, y) for dx in range(length)]
        if any((cx, cy) in reserved or g[cy][cx] != DIRT
               for cx, cy in cells):
            continue
        if bands and not any(bx0 <= x <= bx1 and by0 <= y <= by1
                             for bx0, by0, bx1, by1 in bands):
            continue
        for cx, cy in cells:
            g[cy][cx] = WALL
            reserved.add((cx, cy))
        placed += 1
    return placed


def scatter_steel(g, rng, w, h, count, reserved):
    """Places small steel blocks/pillars inside untouched dirt: they are
    the indestructible punctuation of a cave, so blasts and growth never
    change them."""
    placed = 0
    tries = 0
    while placed < count and tries < 4000:
        tries += 1
        x = rng.randrange(3, w - 4)
        y = rng.randrange(3, h - 4)
        if (x, y) in reserved:
            continue
        # only overwrite pure untouched dirt, never break a boulder/gem fix
        cells = [(x + dx, y + dy) for dy in range(2) for dx in range(2)]
        if any((cx, cy) in reserved or g[cy][cx] != DIRT for cx, cy in cells):
            continue
        for cx, cy in cells:
            g[cy][cx] = STEEL
            reserved.add((cx, cy))
        placed += 1
    return placed


def scatter_amoeba(g, rng, w, h, clusters, reserved):
    """Places amoeba seed cells in carved open space: a small blob that
    the slime grows from (amoeba.nim). Every seed gets a free neighbor so
    it is alive on the first tick instead of instantly enclosed."""
    placed = 0
    tries = 0
    while placed < clusters and tries < 4000:
        tries += 1
        x = rng.randrange(4, w - 4)
        y = rng.randrange(4, h - 4)
        if (x, y) in reserved or g[y][x] != EMPTY:
            continue
        cells = [(x, y), (x + 1, y), (x, y - 1), (x + 1, y - 1)]
        ok = all(
            cx < w - 1 and cy > 0 and (cx, cy) not in reserved and
            g[cy][cx] == EMPTY for cx, cy in cells)
        if not ok:
            continue
        for cx, cy in cells:
            g[cy][cx] = AMOEBA
            reserved.add((cx, cy))
        placed += 1
    return placed


def scatter_big(g, rng, w, h, ring, symbol, count, reserved):
    """Places big/huge boulders into pre-carved hollow pockets BEFORE any
    other placement: each pocket ring must be pure untouched dirt, so the
    carve never orphans other boulders or gems. The pocket gives the
    oversized physics sphere room and prevents deep-penetration pops."""
    placed = 0
    tries = 0
    while placed < count and tries < 4000:
        tries += 1
        x = rng.randrange(3, w - 3)
        y = rng.randrange(3, h - 3)
        if (x, y) in reserved:
            continue
        ok = True
        for py in range(y - ring, y + ring + 1):
            for px in range(x - ring, x + ring + 1):
                if (px, py) in reserved or g[py][px] != DIRT:
                    ok = False
                    break
            if not ok:
                break
        if not ok:
            continue
        for py in range(y - ring, y + ring + 1):
            for px in range(x - ring, x + ring + 1):
                reserved.add((px, py))
                if (px, py) == (x, y + 1):
                    continue      # keep the rock's support solid
                g[py][px] = EMPTY
        g[y][x] = symbol
        placed += 1
    return placed


def scatter(g, rng, w, h, symbol, count, reserved, bands):
    placed = []
    tries = 0
    while len(placed) < count and tries < 4000:
        tries += 1
        x = rng.randrange(2, w - 2)
        y = rng.randrange(2, h - 2)
        if g[y][x] != DIRT or (x, y) in reserved:
            continue
        if not supported(g, x, y):
            continue
        if bands and not any(bx0 <= x <= bx1 and by0 <= y <= by1
                             for bx0, by0, bx1, by1 in bands):
            continue
        g[y][x] = symbol
        placed.append((x, y))
        reserved.add((x, y))
    return placed


def emit(name, section, g, needed, time_limit):
    h = len(g)
    w = len(g[0])
    rows = [''.join(row) for row in g]
    gems = sum(r.count(GEM) for r in rows)
    spawns = [(x, y) for y, r in enumerate(rows)
              for x, c in enumerate(r) if c in SPAWNS]
    assert all(len(r) == w for r in rows), "row width mismatch"
    assert 1 <= len(spawns) <= 4, f"{name}: {len(spawns)} spawns (need 1..4)"
    assert sum(r.count(EXIT) for r in rows) == 1
    assert needed <= gems, f"{name}: needed {needed} > placed {gems}"
    # spawn cells must be distinct and nothing may sit directly above them
    assert len(set(spawns)) == len(spawns), (name, spawns)
    for (x, y) in spawns:
        assert g[y - 1][x] not in BOULDER_ANY and g[y - 1][x] != GEM, \
            (name, x, y)
    # creatures must spawn on open cells (physics would eject them from
    # inside solid dirt, breaking their wall-hugging steering)
    for y in range(h):
        for x in range(w):
            if g[y][x] in ('f', 'b'):
                assert g[y][x - 1] == EMPTY or g[y][x + 1] == EMPTY or \
                    g[y - 1][x] == EMPTY or g[y + 1][x] == EMPTY, \
                    (name, x, y, 'creature enclosed in dirt')
    # the border must be steel: blasts wreck brick walls
    for x in range(w):
        assert g[0][x] == STEEL and g[h - 1][x] == STEEL, (name, x, 'border')
    for y in range(h):
        assert g[y][0] == STEEL and g[y][w - 1] == STEEL, (name, y, 'border')
    # amoeba needs room to grow: subtract it from the quota accounting
    for y in range(1, h - 1):
        for x in range(1, w - 1):
            if g[y][x] == AMOEBA:
                assert g[y][x - 1] in (EMPTY, DIRT) or \
                    g[y][x + 1] in (EMPTY, DIRT) or \
                    g[y - 1][x] in (EMPTY, DIRT) or \
                    g[y + 1][x] in (EMPTY, DIRT), \
                    (name, x, y, 'amoeba has no room to grow')
    # nothing may start mid-air; creatures must spawn in open space
    for y in range(h - 2):
        for x in range(w):
            if g[y][x] in BOULDER_ANY or g[y][x] == GEM:
                assert supported(g, x, y), (name, x, y, g[y][x])
            if g[y][x] in ('f', 'b'):
                assert g[y][x - 1] == EMPTY or g[y][x + 1] == EMPTY, \
                    (name, x, y, 'creature enclosed in dirt')
    print(f"-- {name}: {w}x{h}, {sum(r.count(b) for r in rows for b in 'oOQR')} boulders, {gems} diamonds (need {needed})\n"
          + "\n".join(rows) + "\n")
    lines = [f"[{section}]", f"Name           = \"{name}\"",
             f"NeededDiamonds = {needed}", f"TimeLimit      = {time_limit}",
             f"RowCount       = {len(rows)}"]
    # One row per key: ORX treats #"..."# as a block literal, which keeps
    # the '#' tile characters from being interpreted as list separators.
    for i, r in enumerate(rows):
        lines.append(f'Row{i:<2}          = "{r}"')
    return '\n'.join(lines)


def level1():
    w, h = 40, 22
    rng = random.Random(41)
    g = make_level(w, h)
    reserved = set()
    # start pocket top-left: corridor of dirt cols 4-8 for scripted tests
    ((px, py), (ex, ey)) = (2, 2), (36, 19)
    carve(g, 1, 1, 3, 1)          # elbow room above start
    # extra spawn pockets on the floor for players 2-4 (cols 4, 6, 8)
    for sx, symbol in ((4, '2'), (6, '3'), (8, '4')):
        carve(g, sx, py, sx, py)
        g[py][sx] = symbol
    g[py][px] = START
    reserved |= {(x, py) for x in range(1, 9)} | {(px, py), (ex, ey)}
    # open shaft for the startup-test boulder drop (cols 29-31, rows 2..6)
    carve(g, 29, 2, 31, 6)
    # caverns lower half - candidates for unearthing
    carve(g, 9, 12, 17, 13)
    carve(g, 22, 9, 26, 10)
    carve(g, 4, 16, 12, 17)
    carve(g, 30, 15, 37, 16)
    # exit alcove bottom-right; (35,19) is carved empty so tests can
    # teleport next to the exit deterministically
    carve(g, 35, 18, 37, 17)
    carve(g, 35, 19, 37, 19)
    g[ey][ex] = EXIT
    # boulders on dirt shelves: mostly normal, some small, few big.
    # Cave 1 is the tutorial: modest density, corridor kept clear.
    bands = [(2, 3, 27, 6), (5, 14, 19, 15), (23, 11, 28, 11), (13, 18, 20, 18),
             (32, 4, 37, 6)]
    # keep the startup-test dig path clear of falling rocks: no boulders
    # directly above the corridor the test digs (cols 2-12, rows 3-4)
    for x in range(2, 13):
        for y in range(3, 5):
            reserved.add((x, y))
    # keep the scripted-test dig corridor and exit approach clear
    for x in range(2, 13):
        for y in (3, 4):
            reserved.add((x, y))
    reserved |= {(x, 19) for x in range(35, 38)}
    scatter_big(g, rng, w, h, 1, 'Q', 1, reserved)
    placed = scatter(g, rng, w, h, BOULDER, 14, reserved, bands)
    for i, (bx, by) in enumerate(placed):
        if i % 5 == 3:
            g[by][bx] = 'o'
    # Two bombs in the open row-19 corridor: pick one up and blow a hole.
    carve(g, 5, 19, 9, 19)
    g[19][6] = BOMB
    g[19][8] = BOMB
    reserved |= {(x, 19) for x in range(5, 10)}

    # Co-op boulder: in its own carved pocket at row 18, cols 21-30 (the
    # whole push lane, so the two heroes stand in the open - dirt is a
    # static physics block and a hero teleported into it cannot move). Dirt
    # is a static physics block, so the push lane has to be carved, and it
    # must not sit in a cavern the startup test patrols or blasts (a
    # butterfly could not cross it, and a firefly blast destroys boulders).
    # a fresh pocket in row 18 for the co-op boulder, away from every
    # cavern the startup test's creatures patrol (those cells are reserved
    # for blasts and patrols)
    # A huge boulder (53.76 units across) is wider than one 32-unit cell,
    # so the lane needs three clear rows - otherwise the rock wedges
    # between the dirt above and below and nothing moves it.
    carve(g, 21, 17, 30, 19)
    # Keep the rock's own support solid (same rule scatter_big uses): the
    # boulder rests on the dirt at (25,19) and rolls right along the lane.
    g[19][25] = DIRT
    g[18][25] = COOP_BOULDER
    reserved |= {(x, y) for x in range(21, 31) for y in range(17, 20)}
    # gems: corridor one already placed; others in dirt + some in cavern floors
    gbands = [(2, 4, 20, 9), (9, 12, 17, 13), (4, 16, 12, 17), (21, 8, 38, 13), (13, 18, 20, 19)]
    scatter(g, rng, w, h, GEM, 12, reserved, gbands)
    # steel: a sturdy block in the lower cavern (indestructible)
    scatter_steel(g, rng, w, h, 1, reserved)
    place_brick(g, rng, w, h, 3, reserved)
    # amoeba: one blob in the lower-left cavern, away from the test path
    scatter_amoeba(g, rng, w, h, 1, reserved)
    return emit("First Descent", "Level1", g, 8, 200)


def level2():
    w, h = 48, 26
    rng = random.Random(132)
    g = make_level(w, h)
    reserved = set()
    (px, py), (ex, ey) = (3, 3), (6, h - 3)
    carve(g, 2, 2, 7, 2)
    g[py][px] = START
    g[4][3] = '2'   # corridor floor
    g[5][2] = '3'   # pocket row
    g[6][3] = '4'   # corridor floor
    reserved |= {(2, 3), (3, 3), (4, 3), (5, 3), (ex, ey)}
    # grand central hall with pillars of dirt
    carve(g, 16, 10, 32, 16)
    for x in (20, 24, 28):
        for y in (13, 16):
            g[y][x] = DIRT
    # entry tunnels into the hall so it's reachable from the shafts
    carve(g, 11, 11, 15, 12)
    carve(g, 33, 12, 38, 13)
    carve(g, 20, 8, 28, 9)
    # wide obvious corridor from the start pocket to the left shaft
    carve(g, 4, 3, 8, 5)
    # side shafts
    carve(g, 9, 4, 10, 20)
    carve(g, 38, 6, 39, 18)
    # lower galleries
    carve(g, 12, 19, 24, 20)
    carve(g, 28, 21, 44, 22)
    # exit grotto bottom-left
    carve(g, 4, h - 5, 8, h - 4)
    g[ey][ex] = EXIT
    # wall-hugging creatures: firefly in the left shaft, butterfly in the
    # right one
    place_creature(g, 9, 12, 'f', "Rolling Fields")
    place_creature(g, 39, 16, 'b', "Rolling Fields")
    place_creature(g, 25, 13, 'b', "Rolling Fields")   # grand hall
    place_creature(g, 18, 19, 'f', "Rolling Fields")   # lower gallery
    bands = [(17, 9, 31, 9), (11, 4, 15, 8), (33, 4, 37, 8), (40, 6, 45, 12),
             (18, 17, 30, 17), (12, 18, 24, 18), (29, 20, 43, 20), (2, 6, 8, 12),
             (2, 13, 8, 19), (41, 13, 45, 19), (12, 5, 15, 7), (18, 11, 30, 12),
             (17, 13, 31, 15), (33, 18, 37, 20)]
    scatter_big(g, rng, w, h, 1, 'Q', 3, reserved)
    scatter_big(g, rng, w, h, 2, 'R', 1, reserved)
    placed = scatter(g, rng, w, h, BOULDER, 56, reserved, bands)
    for i, (bx, by) in enumerate(placed):
        if i % 4 == 2:
            g[by][bx] = 'o'
    gbands = [(6, 6, 45, 23), (16, 14, 32, 16), (12, 19, 24, 20), (28, 21, 44, 22)]
    scatter(g, rng, w, h, GEM, 24, reserved, gbands)
    # steel pillars in the dirt between the halls + two amoeba blobs
    scatter_steel(g, rng, w, h, 4, reserved)
    place_brick(g, rng, w, h, 6, reserved)
    scatter_amoeba(g, rng, w, h, 2, reserved)
    return emit("Rolling Fields", "Level2", g, 16, 260)


def level3():
    w, h = 48, 26
    rng = random.Random(777)
    g = make_level(w, h)
    reserved = set()
    (px, py), (ex, ey) = (w - 4, 3), (w // 2, h - 3)
    carve(g, w - 6, 2, w - 2, 2)
    g[py][px] = START
    g[2][w - 5] = '2'
    g[2][w - 3] = '3'
    g[2][w - 2] = '4'
    reserved |= {(x, 3) for x in range(w - 6, w - 2)} | {(px, py), (ex, ey)}
    # twin vaults linked by a low crawl
    carve(g, 6, 14, 20, 18)
    carve(g, 27, 8, 42, 12)
    carve(g, 21, 15, 26, 16)
    # deep lower mine
    carve(g, 8, 21, 40, 22)
    for x in range(14, 42, 7):
        g[22][x] = DIRT
    # exit crucible, guarded
    carve(g, w // 2 - 1, h - 5, w // 2 + 1, h - 4)
    g[ey][ex] = EXIT
    g[h - 4][w // 2 - 2] = BOULDER
    g[h - 4][w // 2 + 2] = BOULDER
    reserved |= {(w // 2 - 2, h - 4), (w // 2 + 2, h - 4)}
    # creatures: firefly in the upper vault, butterfly in the lower mine
    place_creature(g, 35, 10, 'f', "Deep Vault")
    place_creature(g, 24, 21, 'b', "Deep Vault")
    place_creature(g, 13, 16, 'b', "Deep Vault")   # twin vaults
    place_creature(g, 30, 21, 'f', "Deep Vault")   # lower mine
    bands = [(3, 4, 19, 10), (28, 6, 44, 7), (7, 13, 19, 13), (28, 13, 41, 13),
             (9, 20, 39, 20), (21, 14, 26, 14), (2, 16, 17, 19),
             (2, 10, 20, 12), (24, 17, 45, 18), (28, 4, 45, 5),
             (13, 4, 26, 5), (3, 12, 6, 17), (42, 8, 45, 12)]
    scatter_big(g, rng, w, h, 1, 'Q', 3, reserved)
    scatter_big(g, rng, w, h, 2, 'R', 2, reserved)
    placed = scatter(g, rng, w, h, BOULDER, 72, reserved, bands)
    for i, (bx, by) in enumerate(placed):
        if i % 4 == 1:
            g[by][bx] = 'o'
    gbands = [(4, 4, 44, 23), (6, 16, 20, 18), (27, 10, 42, 12), (8, 21, 40, 22)]
    scatter(g, rng, w, h, GEM, 30, reserved, gbands)
    scatter_steel(g, rng, w, h, 6, reserved)
    place_brick(g, rng, w, h, 8, reserved)
    scatter_amoeba(g, rng, w, h, 3, reserved)
    return emit("Deep Vault", "Level3", g, 20, 320)


def level4():
    """Rumbling Depths: a wide chasm crossed by dirt bridges."""
    w, h = 56, 30
    rng = random.Random(2024)
    g = make_level(w, h)
    reserved = set()
    (px, py), (ex, ey) = (3, 3), (w - 4, h - 3)
    carve(g, 2, 2, 5, 2)
    g[py][px] = START
    reserved |= {(x, 3) for x in range(2, 6)} | {(px, py), (ex, ey)}
    # central chasm with dirt bridges
    carve(g, 12, 8, 44, 20)
    for x in (18, 24, 30, 36, 40):
        g[14][x] = DIRT
        g[18][x] = DIRT
    # side shafts
    carve(g, 6, 4, 8, 24)
    carve(g, 48, 5, 49, 22)
    # lower tunnel network
    carve(g, 10, 22, 20, 23)
    carve(g, 24, 24, 40, 25)
    carve(g, 42, 21, 47, 22)
    # exit alcove bottom right
    carve(g, w - 8, h - 5, w - 2, h - 4)
    g[ey][ex] = EXIT
    # creatures
    place_creature(g, 7, 10, 'f', "Rumbling Depths")
    place_creature(g, 30, 19, 'f', "Rumbling Depths")
    place_creature(g, 49, 20, 'b', "Rumbling Depths")
    place_creature(g, 30, 15, 'b', "Rumbling Depths")   # grand hall
    place_creature(g, 32, 24, 'f', "Rumbling Depths")   # lower galleries
    bands = [(9, 4, 15, 7), (13, 21, 19, 23), (12, 9, 44, 19), (50, 6, 53, 21),
             (24, 24, 40, 25), (42, 21, 47, 22), (2, 6, 8, 12), (2, 14, 8, 20),
             (50, 4, 53, 5), (21, 5, 26, 6), (33, 2, 41, 3)]
    scatter_big(g, rng, w, h, 1, 'Q', 4, reserved)
    scatter_big(g, rng, w, h, 2, 'R', 2, reserved)
    placed = scatter(g, rng, w, h, BOULDER, 72, reserved, bands)
    for i, (bx, by) in enumerate(placed):
        if i % 4 == 2:
            g[by][bx] = 'o'
    gbands = [(13, 9, 43, 19), (10, 22, 20, 23), (24, 24, 40, 25), (6, 13, 8, 20),
              (48, 8, 49, 18), (2, 9, 8, 12), (30, 2, 38, 3)]
    scatter(g, rng, w, h, GEM, 32, reserved, gbands)
    scatter_steel(g, rng, w, h, 6, reserved)
    place_brick(g, rng, w, h, 8, reserved)
    scatter_amoeba(g, rng, w, h, 3, reserved)
    return emit("Rumbling Depths", "Level4", g, 20, 380)


def level5():
    """The Final Chamber: dense halls, guarded exit."""
    w, h = 56, 30
    rng = random.Random(5150)
    g = make_level(w, h)
    reserved = set()
    (px, py), (ex, ey) = (w - 5, 3), (w // 2, h - 3)
    carve(g, w - 8, 2, w - 3, 2)
    g[py][px] = START
    reserved |= {(x, 3) for x in range(w - 8, w - 2)} | {(px, py), (ex, ey)}
    # twin halls
    carve(g, 8, 10, 22, 16)
    carve(g, 32, 6, 46, 12)
    # connecting crawl
    carve(g, 23, 13, 31, 14)
    # deep mine
    carve(g, 10, 21, 34, 23)
    carve(g, 38, 20, 48, 22)
    # exit crucible
    carve(g, w // 2 - 2, h - 5, w // 2 + 2, h - 4)
    g[ey][ex] = EXIT
    # creatures
    place_creature(g, 15, 13, 'f', "The Final Chamber")
    place_creature(g, 40, 8, 'b', "The Final Chamber")
    place_creature(g, 28, 22, 'b', "The Final Chamber")
    place_creature(g, 40, 9, 'f', "The Final Chamber")   # upper chamber
    place_creature(g, 20, 22, 'b', "The Final Chamber")  # lower mine
    # huge boulder guards at the exit
    g[h - 4][w // 2 - 4] = 'R'
    g[h - 4][w // 2 + 4] = 'R'
    reserved |= {(w // 2 - 4, h - 4), (w // 2 + 4, h - 4)}
    bands = [(9, 4, 21, 9), (33, 4, 45, 5), (8, 10, 22, 16), (32, 6, 46, 12),
             (10, 21, 34, 23), (38, 20, 48, 22), (2, 6, 6, 12), (2, 14, 7, 19),
             (50, 4, 53, 12), (49, 14, 53, 19), (24, 8, 30, 9), (23, 13, 31, 14),
             (2, 21, 9, 23), (24, 18, 44, 19)]
    scatter_big(g, rng, w, h, 1, 'Q', 4, reserved)
    scatter_big(g, rng, w, h, 2, 'R', 3, reserved)
    placed = scatter(g, rng, w, h, BOULDER, 88, reserved, bands)
    for i, (bx, by) in enumerate(placed):
        if i % 4 == 1:
            g[by][bx] = 'o'
    gbands = [(8, 10, 22, 16), (32, 6, 46, 12), (10, 21, 34, 23), (38, 20, 48, 22),
              (2, 7, 7, 20), (50, 5, 53, 20), (23, 9, 30, 13), (24, 17, 46, 19)]
    scatter(g, rng, w, h, GEM, 36, reserved, gbands)
    scatter_steel(g, rng, w, h, 8, reserved)
    place_brick(g, rng, w, h, 9, reserved)
    scatter_amoeba(g, rng, w, h, 3, reserved)
    return emit("The Final Chamber", "Level5", g, 26, 450)


def level6():
    """The Shafts: a tall mine crossed by four open shafts. Everything you
    dig falls the length of the cave, so the descent has to be timed."""
    w, h = 40, 58
    rng = random.Random(6061)
    g = make_level(w, h)
    reserved = set()
    (px, py), (ex, ey) = (2, 2), (20, h - 4)
    carve(g, 1, 1, 8, 4)
    g[py][px] = START
    g[2][4] = '2'
    g[3][5] = '3'
    g[4][6] = '4'
    reserved |= {(x, y) for x in range(1, 9) for y in range(1, 5)}
    reserved |= {(px, py), (ex, ey)}
    # four long vertical shafts, staggered so the route snakes downward
    for x0, y0, x1, y1 in ((10, 6, 12, 52), (17, 12, 19, 30),
                           (24, 6, 26, 50), (31, 14, 33, 44)):
        carve(g, x0, y0, x1, y1)
    # connectors: start -> shaft 1 -> 2 -> 3 -> 4 and on to the bottom
    carve(g, 8, 5, 12, 7)
    carve(g, 12, 20, 19, 21)
    carve(g, 19, 30, 26, 31)
    carve(g, 26, 44, 33, 45)
    carve(g, 12, 52, 26, 53)
    carve(g, 22, 45, 24, 50)
    carve(g, 17, 53, 23, 55)
    # exit chamber at the very bottom, with a little headroom
    carve(g, 16, 54, 24, 56)
    g[ey][ex] = EXIT
    # side chambers so the shafts are not the only route
    carve(g, 3, 14, 9, 20)
    carve(g, 3, 30, 9, 36)
    carve(g, 3, 44, 9, 50)
    carve(g, 34, 20, 37, 26)
    carve(g, 34, 34, 37, 40)
    # wall huggers patrol every shaft
    bands = [(2, 5, w - 3, h - 3)]
    scatter_big(g, rng, w, h, 1, 'Q', 4, reserved)
    scatter_big(g, rng, w, h, 2, 'R', 1, reserved)
    placed = scatter(g, rng, w, h, BOULDER, 54, reserved, bands)
    for i, (bx, by) in enumerate(placed):
        if i % 5 == 2:
            g[by][bx] = 'o'
    scatter(g, rng, w, h, GEM, 30, reserved, bands)
    scatter_steel(g, rng, w, h, 6, reserved)
    place_brick(g, rng, w, h, 8, reserved)
    scatter_amoeba(g, rng, w, h, 2, reserved)
    for cx, cy, sym in ((11, 16, 'f'), (18, 24, 'b'), (25, 34, 'f'),
                        (32, 30, 'b'), (11, 40, 'f'), (25, 47, 'b')):
        place_creature_near(g, cx, cy, sym, "The Shafts")
    return emit("The Shafts", "Level6", g, 16, 420)


def level7():
    """Butterfly Garden: wide open gardens where the wall huggers do the
    mining for you - drop a boulder on a butterfly and its blast turns the
    surrounding cells into diamonds."""
    w, h = 64, 34
    rng = random.Random(7070)
    g = make_level(w, h)
    reserved = set()
    (px, py), (ex, ey) = (2, 2), (w - 4, h - 4)
    carve(g, 1, 1, 8, 4)
    g[py][px] = START
    g[2][4] = '2'
    g[3][6] = '3'
    g[4][7] = '4'
    reserved |= {(x, y) for x in range(1, 9) for y in range(1, 5)}
    reserved |= {(px, py), (ex, ey)}
    # three long gardens
    carve(g, 11, 6, 26, 14)
    carve(g, 30, 5, 46, 12)
    carve(g, 49, 8, 61, 18)
    carve(g, 11, 19, 30, 27)
    carve(g, 35, 16, 52, 24)
    # dirt islands inside the gardens so they are not bare shells
    place_islands(g, ((14, 8, 3, 2), (22, 11, 2, 2), (33, 7, 3, 2),
                      (41, 10, 3, 1), (52, 11, 3, 3), (56, 15, 2, 2),
                      (14, 21, 3, 2), (22, 25, 3, 1), (39, 19, 3, 2),
                      (46, 22, 3, 2)))
    # crawlways joining them
    carve(g, 6, 8, 12, 9)
    carve(g, 26, 10, 31, 11)
    carve(g, 46, 8, 50, 9)
    carve(g, 27, 22, 36, 23)
    carve(g, 30, 28, 35, 30)
    carve(g, 52, 24, 57, 25)
    # exit alcove bottom-right
    carve(g, w - 10, h - 5, w - 2, h - 4)
    g[ey][ex] = EXIT
    # dense brick walls (butterfly blasts wreck them) and boulders
    bands = [(2, 5, w - 3, h - 3)]
    scatter_big(g, rng, w, h, 1, 'Q', 5, reserved)
    scatter_big(g, rng, w, h, 2, 'R', 2, reserved)
    placed = scatter(g, rng, w, h, BOULDER, 66, reserved, bands)
    for i, (bx, by) in enumerate(placed):
        if i % 4 == 1:
            g[by][bx] = 'o'
    scatter(g, rng, w, h, GEM, 34, reserved, bands)
    scatter_steel(g, rng, w, h, 8, reserved)
    place_brick(g, rng, w, h, 18, reserved)
    scatter_amoeba(g, rng, w, h, 3, reserved)
    # the garden's inhabitants: mostly butterflies
    for cx, cy, sym in ((16, 10, 'b'), (22, 8, 'b'), (36, 9, 'b'),
                        (42, 8, 'b'), (55, 13, 'b'), (58, 11, 'b'),
                        (17, 23, 'b'), (26, 20, 'b'), (44, 20, 'b'),
                        (49, 22, 'b')):
        place_creature_near(g, cx, cy, sym, "Butterfly Garden")
    for cx, cy in ((12, 12), (31, 10), (61, 16), (12, 26), (35, 28)):
        place_creature_near(g, cx, cy, 'f', "Butterfly Garden")
    return emit("Butterfly Garden", "Level7", g, 22, 380)


def level8():
    """Slime Works: five amoeba blobs share the cave. Wall one in and it
    turns into diamonds; let any of them grow past 200 cells and it turns
    into boulders instead."""
    w, h = 60, 34
    rng = random.Random(8080)
    g = make_level(w, h)
    reserved = set()
    (px, py), (ex, ey) = (w - 5, 3), (w // 2, h - 4)
    carve(g, w - 8, 2, w - 2, 4)
    g[py][px] = START
    g[3][w - 7] = '2'
    g[4][w - 9] = '3'
    g[2][w - 6] = '4'
    reserved |= {(x, y) for x in range(w - 9, w - 2) for y in range(2, 5)}
    reserved |= {(px, py), (ex, ey)}
    # vats linked by narrow necks, so a blob can be sealed off
    for x0, y0, x1, y1 in ((8, 6, 18, 12), (24, 5, 34, 11),
                           (40, 7, 52, 13), (12, 20, 24, 27),
                           (34, 19, 46, 26)):
        carve(g, x0, y0, x1, y1)
    carve(g, 18, 9, 24, 10)
    carve(g, 34, 8, 40, 9)
    carve(g, 52, 12, 56, 18)
    carve(g, 50, 15, 57, 18)
    carve(g, 24, 24, 34, 25)
    carve(g, 26, 12, 31, 16)
    carve(g, 18, 27, 22, 30)
    carve(g, 26, 27, 31, 29)
    # exit crucible at the bottom centre, guarded
    carve(g, w // 2 - 3, h - 5, w // 2 + 3, h - 4)
    g[ey][ex] = EXIT
    g[h - 4][w // 2 - 5] = 'Q'
    g[h - 4][w // 2 + 5] = 'Q'
    reserved |= {(w // 2 - 5, h - 4), (w // 2 + 5, h - 4)}
    bands = [(2, 5, w - 3, h - 3)]
    scatter_big(g, rng, w, h, 1, 'Q', 5, reserved)
    scatter_big(g, rng, w, h, 2, 'R', 2, reserved)
    placed = scatter(g, rng, w, h, BOULDER, 60, reserved, bands)
    for i, (bx, by) in enumerate(placed):
        if i % 5 == 3:
            g[by][bx] = 'o'
    scatter(g, rng, w, h, GEM, 26, reserved, bands)
    scatter_steel(g, rng, w, h, 10, reserved)
    place_brick(g, rng, w, h, 10, reserved)
    scatter_amoeba(g, rng, w, h, 5, reserved)
    # a few creatures patrol the crawlways
    for cx, cy, sym in ((21, 9, 'f'), (37, 8, 'b'), (28, 14, 'b'),
                        (20, 29, 'f'), (44, 20, 'b'), (12, 24, 'f')):
        place_creature_near(g, cx, cy, sym, "Slime Works")
    return emit("Slime Works", "Level8", g, 18, 400)


def level9():
    """The Grand Cavern: the biggest cave in the game. Three long halls,
    cave-wide boulder fields and a lot of ground to cover before the clock
    runs out."""
    w, h = 88, 50
    rng = random.Random(9090)
    g = make_level(w, h)
    reserved = set()
    (px, py), (ex, ey) = (3, 3), (w // 2, h - 5)
    carve(g, 1, 1, 10, 7)
    g[py][px] = START
    g[3][6] = '2'
    g[4][8] = '3'
    g[5][9] = '4'
    reserved |= {(x, y) for x in range(1, 11) for y in range(1, 8)}
    reserved |= {(px, py), (ex, ey)}
    # upper gallery, grand hall, lower gallery and the deep mine
    carve(g, 14, 10, 52, 17)
    carve(g, 20, 22, 68, 33)
    carve(g, 12, 38, 46, 43)
    carve(g, 52, 36, 78, 42)
    # dirt pillars and ledges break up the open halls
    for x in range(26, 64, 9):
        for y in (25, 28, 31):
            g[y][x] = DIRT
    for x in range(58, 86, 4):
        g[15][x] = DIRT
    place_islands(g, ((18, 12, 4, 2), (30, 14, 4, 2), (44, 12, 4, 2),
                      (56, 14, 4, 2), (24, 24, 3, 3), (42, 27, 3, 3),
                      (58, 24, 4, 3), (66, 29, 3, 2), (16, 40, 4, 2),
                      (28, 41, 4, 2), (40, 39, 3, 2), (58, 39, 4, 2),
                      (70, 38, 4, 2)))
    # shafts and crawlways that stitch the halls together
    carve(g, 8, 7, 16, 9)
    carve(g, 4, 9, 9, 20)
    carve(g, 50, 18, 56, 21)
    carve(g, 74, 14, 80, 21)
    carve(g, 78, 22, 84, 34)
    carve(g, 30, 34, 38, 37)
    carve(g, 60, 34, 68, 37)
    carve(g, 46, 37, 52, 39)
    # exit crucible bottom centre, entered straight from the lower gallery
    carve(g, w // 2 - 4, h - 6, w // 2 + 4, h - 3)
    g[ey][ex] = EXIT
    g[h - 5][w // 2 - 6] = 'R'
    g[h - 5][w // 2 + 6] = 'R'
    reserved |= {(w // 2 - 6, h - 5), (w // 2 + 6, h - 5)}
    bands = [(2, 4, w - 3, h - 3)]
    scatter_big(g, rng, w, h, 1, 'Q', 10, reserved)
    scatter_big(g, rng, w, h, 2, 'R', 5, reserved)
    placed = scatter(g, rng, w, h, BOULDER, 150, reserved, bands)
    for i, (bx, by) in enumerate(placed):
        if i % 4 == 2:
            g[by][bx] = 'o'
    scatter(g, rng, w, h, GEM, 62, reserved, bands)
    scatter_steel(g, rng, w, h, 16, reserved)
    place_brick(g, rng, w, h, 18, reserved)
    scatter_amoeba(g, rng, w, h, 6, reserved)
    # creatures: a firefly and a butterfly in every hall
    for cx, cy, sym in ((20, 13, 'f'), (44, 14, 'b'), (30, 25, 'b'),
                        (56, 30, 'f'), (82, 30, 'b'), (20, 40, 'f'),
                        (40, 41, 'b'), (60, 39, 'f'), (74, 38, 'b'),
                        (70, 26, 'b'), (16, 16, 'f')):
        place_creature_near(g, cx, cy, sym, "The Grand Cavern")
    return emit("The Grand Cavern", "Level9", g, 40, 620)


def level10():
    """The Crucible: the last and tightest cave. Everything is closer, the
    boulders are bigger and the exit sits under a guard of huge rocks."""
    w, h = 64, 38
    rng = random.Random(1010)
    g = make_level(w, h)
    reserved = set()
    (px, py), (ex, ey) = (2, 2), (w // 2, h - 5)
    carve(g, 1, 1, 8, 5)
    g[py][px] = START
    g[2][4] = '2'
    g[3][6] = '3'
    g[4][7] = '4'
    reserved |= {(x, y) for x in range(1, 9) for y in range(1, 6)}
    reserved |= {(px, py), (ex, ey)}
    # four hugging chambers around a central stack
    carve(g, 11, 8, 24, 16)
    carve(g, 39, 8, 52, 16)
    carve(g, 11, 21, 24, 29)
    carve(g, 39, 21, 52, 29)
    place_islands(g, ((14, 10, 3, 2), (20, 14, 2, 2), (42, 10, 3, 2),
                      (48, 14, 2, 2), (14, 23, 3, 2), (20, 27, 2, 2),
                      (42, 23, 3, 2), (48, 27, 2, 2)))
    # crawlways: start -> west chambers, and around the central stack
    carve(g, 6, 6, 12, 8)
    carve(g, 4, 9, 10, 20)
    carve(g, 12, 17, 22, 19)
    carve(g, 24, 12, 40, 14)
    carve(g, 52, 12, 58, 13)
    carve(g, 56, 14, 61, 23)
    carve(g, 24, 24, 40, 26)
    carve(g, 12, 30, 22, 32)
    carve(g, 23, 31, 29, 32)
    carve(g, 42, 30, 52, 32)
    # exit crucible, guarded by huge rocks
    carve(g, w // 2 - 3, h - 6, w // 2 + 3, h - 4)
    g[ey][ex] = EXIT
    g[h - 5][w // 2 - 5] = 'R'
    g[h - 5][w // 2 + 5] = 'R'
    g[h - 5][w // 2 - 8] = 'Q'
    g[h - 5][w // 2 + 8] = 'Q'
    reserved |= {(w // 2 - 5, h - 5), (w // 2 + 5, h - 5),
                 (w // 2 - 8, h - 5), (w // 2 + 8, h - 5)}
    # the central stack is solid rock: steel ring with a hollow core
    carve(g, 27, 16, 37, 23)
    for x in range(27, 38, 3):
        g[16][x] = STEEL
        g[23][x] = STEEL
    for y in range(16, 24):
        g[y][27] = STEEL
        g[y][37] = STEEL
    reserved |= {(x, y) for x in range(27, 38) for y in range(16, 24)}
    bands = [(2, 6, w - 3, h - 3)]
    scatter_big(g, rng, w, h, 1, 'Q', 7, reserved)
    scatter_big(g, rng, w, h, 2, 'R', 4, reserved)
    placed = scatter(g, rng, w, h, BOULDER, 78, reserved, bands)
    for i, (bx, by) in enumerate(placed):
        if i % 3 == 1:
            g[by][bx] = 'o'
    scatter(g, rng, w, h, GEM, 34, reserved, bands)
    scatter_steel(g, rng, w, h, 10, reserved)
    place_brick(g, rng, w, h, 14, reserved)
    scatter_amoeba(g, rng, w, h, 4, reserved)
    for cx, cy, sym in ((17, 12, 'b'), (46, 12, 'f'), (17, 25, 'f'),
                        (46, 25, 'b'), (32, 18, 'b'), (32, 21, 'f'),
                        (58, 18, 'b'), (15, 30, 'f')):
        place_creature_near(g, cx, cy, sym, "The Crucible")
    return emit("The Crucible", "Level10", g, 24, 480)


if __name__ == '__main__':
    parts = ["; Rockrun levels - generated by tools/genlevels.py",
             "; '#' brick wall  'W' steel wall  '.' dirt  ' ' empty",
             "; 'O' boulder  'o'/'Q'/'R' small/big/huge boulder  'D' diamond",
             "; 'E' exit  'f' firefly  'b' butterfly  'a' amoeba",
             "; '@'/'2'/'3'/'4' player spawns (P1-P4)",
             ""]
    for fn in (level1, level2, level3, level4, level5,
               level6, level7, level8, level9, level10):
        parts.append(fn())
        parts.append("")
    out = '\n'.join(parts)
    here = os.path.dirname(os.path.abspath(__file__))
    target = os.path.join(here, '..', 'data', 'config', 'levels.ini')
    with open(target, 'w') as f:
        f.write(out)
    print(f"wrote {target}")
