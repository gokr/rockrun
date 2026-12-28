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


def carve(g, x0, y0, x1, y1):
    for y in range(y0, y1 + 1):
        for x in range(x0, x1 + 1):
            g[y][x] = EMPTY


BOULDER_ANY = {'o', 'O', 'Q', 'R'}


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


if __name__ == '__main__':
    parts = ["; Rockrun levels - generated by tools/genlevels.py",
             "; '#' brick wall  'W' steel wall  '.' dirt  ' ' empty",
             "; 'O' boulder  'o'/'Q'/'R' small/big/huge boulder  'D' diamond",
             "; 'E' exit  'f' firefly  'b' butterfly  'a' amoeba",
             "; '@'/'2'/'3'/'4' player spawns (P1-P4)",
             ""]
    for fn in (level1, level2, level3, level4, level5):
        parts.append(fn())
        parts.append("")
    out = '\n'.join(parts)
    here = os.path.dirname(os.path.abspath(__file__))
    target = os.path.join(here, '..', 'data', 'config', 'levels.ini')
    with open(target, 'w') as f:
        f.write(out)
    print(f"wrote {target}")
