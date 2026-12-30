"""Generate Rockrun's procedural textures (CC0, self-made).

All gameplay textures are rendered at 4x the legacy density so they stay
crisp on 1080p and 4K displays. World/object configs compensate with
proportionally smaller object scales, so world units and physics stay
identical.

Writes 256x256 RGBA PNGs for cells/objects, 1024x256 4-frame horizontal
strips for the creatures, and 96x96 animation frames (2/2/3 frames per
row) for the four miners:
- boulder.png, boulder_small.png, boulder_big.png: irregular rocky
  boulders with shading, speckles and highlight, in three sizes.
- diamond.png: faceted teal crystal with glow and specular lines.
- dirt.png: organic sand block with speckle noise.
- wall.png, exit.png: high-resolution vector redraws of the brick wall
  and exit hatch motifs (matching the original 64px layouts).
- firefly.png, butterfly.png: 4-frame wing-flap animation strips.
Deterministic (seeded) so regeneration is reproducible.
"""
import math
import os
import random

# Output next to the repo the script lives in (was hardcoded to the
# main worktree, which corrupts it when run from a worktree).
OUT_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data", "texture")
SOUND_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data", "sound")

from PIL import Image, ImageDraw, ImageFilter

LEGACY_SIZE = 64
TEX_SCALE = 4
SIZE = LEGACY_SIZE * TEX_SCALE
MINER_SIZE = 96
MINER_SUPERSAMPLE = 4
rng = random.Random(7)


def block_noise(size, sigma):
    """Coarse procedural noise upscaled to the high-resolution canvas.

    Image.effect_noise at full 256px would produce a different grain
    frequency than the original 64px art; generating at the legacy grid
    and upscaling keeps the same broad mottling at every resolution.
    """
    side = max(8, int(round(size / TEX_SCALE)))
    return Image.effect_noise((side, side), sigma).convert("RGB").resize(
        (size, size), Image.Resampling.BICUBIC)


def radial_shade(size, rgb, strength=0.55, center=(0.38, 0.32)):
    img = Image.new("RGB", (size, size), rgb)
    px = img.load()
    for y in range(size):
        for x in range(size):
            d = math.hypot(x / size - center[0], y / size - center[1])
            f = max(0.0, 1.0 - strength * d * 1.6)
            r, g, b = px[x, y]
            px[x, y] = (int(r * f), int(g * f), int(b * f))
    return img


def make_boulder(name, frac, seed):
    """Boulder occupying `frac` of the tile, rocky irregular polygon."""
    r = random.Random(seed)
    size = SIZE
    s = size / float(LEGACY_SIZE)
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))

    rad = frac * size / 2
    cx = size / 2 + r.uniform(-1.0, 1.0) * s
    cy = size / 2 + r.uniform(-1.0, 1.0) * s
    n = r.randint(9, 12)
    base_pts = []
    for i in range(n):
        ang = 2 * math.pi * i / n
        wobble = r.uniform(0.9, 1.0)
        px = cx + math.cos(ang) * rad * wobble
        py = cy + math.sin(ang) * rad * wobble * r.uniform(0.94, 1.02)
        base_pts.append((px, py))

    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).polygon(base_pts, fill=255)

    shade = radial_shade(size, (178, 166, 148), strength=0.55,
                         center=(0.35, 0.28))
    # strata noise
    noise = block_noise(size, 24)
    shade = Image.blend(shade, noise, 0.14)
    # broad dark facets
    facets = Image.new("RGB", (size, size), (0, 0, 0))
    fd = ImageDraw.Draw(facets)
    for _ in range(5):
        ang = r.uniform(0, 2 * math.pi)
        fx = cx + math.cos(ang) * rad * r.uniform(0.2, 0.7)
        fy = cy + math.sin(ang) * rad * r.uniform(0.2, 0.7)
        fw = rad * r.uniform(0.5, 0.9)
        fd.ellipse([fx - fw, fy - fw, fx + fw, fy + fw],
                   fill=tuple(r.randint(18, 42) for _ in range(3)))
    facets = facets.filter(ImageFilter.GaussianBlur(size * 0.09))
    shade = Image.composite(
        Image.eval(shade, lambda v: v,), shade, mask)
    subs = Image.new("RGB", (size, size), (0, 0, 0))
    subs.paste(shade, (0, 0))
    shade = Image.eval(
        Image.blend(subs, facets, 0.12), lambda v: min(255, v))

    img.paste(shade, (0, 0), mask)
    # top-left highlight rim
    rim = ImageDraw.Draw(img)
    for i in range(len(base_pts)):
        p1 = base_pts[i]
        p2 = base_pts[(i + 1) % len(base_pts)]
        mx = (p1[0] + p2[0]) / 2
        my = (p1[1] + p2[1]) / 2
        if (mx - cx) + (my - cy) < 0:
            rim.line([p1, p2], fill=(235, 228, 210, 230),
                     width=max(1, int(round(3 * s))))
    img.putalpha(mask)

    # soft drop shadow, close and subtle
    shadow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    sh = Image.new("L", (size, size), 0)
    ImageDraw.Draw(sh).polygon(base_pts, fill=70)
    sh = sh.filter(ImageFilter.GaussianBlur(1.5 * s))
    shadow.putalpha(sh)
    final = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    final.paste(shadow, (max(1, int(round(s))), max(1, int(round(s)))),
                shadow)
    final.paste(img, (0, 0), mask)
    final.save(os.path.join(OUT_DIR, f"{name}.png"))
    return final


def make_diamond(seed):
    r = random.Random(seed)
    size = SIZE
    s = size / float(LEGACY_SIZE)
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))

    cx, cy = size / 2, size / 2
    # crystal silhouette: table + culet facets (fills the canvas)
    w = size * 0.47
    table_y = cy - size * 0.34
    belt_y = cy - size * 0.04
    culet_y = cy + size * 0.42
    left_top, right_top = cx - w * 0.72, cx + w * 0.72
    left_belt, right_belt = cx - w, cx + w
    top_pts = [(left_top, table_y), (right_top, table_y),
               (right_belt, belt_y), (left_belt, belt_y)]
    bot_pts = [(left_belt, belt_y), (right_belt, belt_y), (cx, culet_y)]

    mask = Image.new("L", (size, size), 0)
    md = ImageDraw.Draw(mask)
    md.polygon(top_pts, fill=255)
    md.polygon(bot_pts, fill=255)

    # vertical gradient teal -> deep blue
    grad = Image.new("RGB", (size, size))
    gp = grad.load()
    top_c = (95, 235, 235)
    mid_c = (40, 160, 230)
    bot_c = (24, 60, 200)
    for y in range(size):
        t = y / size
        if y < belt_y:
            k = (y - table_y + 8 * s) / (belt_y - table_y + 8 * s)
            c = tuple(int(top_c[i] + (mid_c[i] - top_c[i]) * k) for i in range(3))
        else:
            k = (y - belt_y) / max(1, culet_y - belt_y)
            c = tuple(int(mid_c[i] + (bot_c[i] - mid_c[i]) * k) for i in range(3))
        for x in range(size):
            gp[x, y] = c

    # facet lines
    d = ImageDraw.Draw(grad)
    line = (210, 255, 255)
    table_w = (right_top - left_top) / 6
    for i in range(1, 6):
        tx = left_top + table_w * i
        k = i / 6
        bx = left_belt + (right_belt - left_belt) * k
        d.line([(tx, table_y), (bx, belt_y)], fill=line,
               width=max(1, int(round(2 * s))))
        d.line([(bx, belt_y + 2 * s), (cx, culet_y)],
               fill=(170, 230, 250), width=max(1, int(round(1 * s))))
    # specular sparkle
    d.ellipse([cx - 8 * s, table_y - 4 * s, cx + 4 * s, table_y + 8 * s],
              fill=(245, 255, 255))

    grad = grad.filter(ImageFilter.GaussianBlur(0.5 * s))
    img.paste(grad, (0, 0), mask)

    # outer glow
    glow = Image.new("L", (size, size), 0)
    gd = ImageDraw.Draw(glow)
    gd.polygon(top_pts, fill=90)
    gd.polygon(bot_pts, fill=90)
    glow = glow.filter(ImageFilter.GaussianBlur(4 * s))
    glow_img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    glow_img.paste(Image.new("RGB", (size, size), (60, 210, 240)), (0, 0), glow)
    final = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    final.paste(glow_img, (0, 0), glow)
    final.paste(img, (0, 0), mask)
    final.save(os.path.join(OUT_DIR, "diamond.png"))
    return final


def make_steel():
    """Steel wall: cool blue-grey riveted plate with a bright bevel, so
    indestructible cells read clearly different from the brick wall."""
    size = SIZE
    s = size / float(LEGACY_SIZE)
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.rectangle([0, 0, size - 1, size - 1], fill=(96, 110, 128, 255))
    # inner plate
    d.rectangle([6 * s, 6 * s, size - 1 - 6 * s, size - 1 - 6 * s],
                fill=(126, 142, 162, 255))
    bevel = max(1, int(round(3 * s)))
    # bevel: light top/left, dark bottom/right
    d.line([(6 * s, 6 * s), (size - 1 - 6 * s, 6 * s)],
           fill=(190, 208, 228, 255), width=bevel)
    d.line([(6 * s, 6 * s), (6 * s, size - 1 - 6 * s)],
           fill=(190, 208, 228, 255), width=bevel)
    d.line([(size - 1 - 6 * s, 6 * s), (size - 1 - 6 * s, size - 1 - 6 * s)],
           fill=(58, 68, 84, 255), width=bevel)
    d.line([(6 * s, size - 1 - 6 * s), (size - 1 - 6 * s, size - 1 - 6 * s)],
           fill=(58, 68, 84, 255), width=bevel)
    # rivets in the corners
    for cx, cy in ((16 * s, 16 * s), (size - 17 * s, 16 * s),
                   (16 * s, size - 17 * s), (size - 17 * s, size - 17 * s)):
        d.ellipse([cx - 4 * s, cy - 4 * s, cx + 4 * s, cy + 4 * s],
                  fill=(56, 66, 80, 255))
        d.ellipse([cx - 3 * s, cy - 3 * s, cx + 2 * s, cy + 2 * s],
                  fill=(196, 212, 232, 255))
    # brushed-metal streaks
    step = max(1, int(round(6 * s)))
    for y in range(int(12 * s), int(size - 10 * s), step):
        d.line([(12 * s, y), (size - 12 * s, y)], fill=(140, 156, 176, 255),
               width=max(1, int(round(s))))
    img.save(os.path.join(OUT_DIR, "steel.png"))
    return img


def periodic_field(size, seed, waves_count=10):
    """Seamless periodic grayscale field (wraps in both axes): each wave
    uses integer frequencies, so tiling the result never shows an edge."""
    r = random.Random(seed)
    waves = []
    for _ in range(waves_count):
        kx = r.randint(1, 4)
        ky = r.randint(1, 4)
        phase = r.uniform(0.0, 2.0 * math.pi)
        amp = r.uniform(0.2, 1.0)
        waves.append((kx, ky, phase, amp))
    total = sum(w[3] for w in waves)
    out = Image.new("L", (size, size))
    px = out.load()
    tau = 2.0 * math.pi
    for y in range(size):
        fy = y / size
        for x in range(size):
            fx = x / size
            v = 0.0
            for kx, ky, phase, amp in waves:
                v += amp * math.sin(tau * (kx * fx + ky * fy) + phase)
            px[x, y] = int(max(0, min(255, 128.0 + 127.0 * v / total)))
    return out


def make_amoeba(seed):
    """Amoeba slime: a seamless, full-bleed slime texture rendered as a
    4-frame looping strip (1024x256, 256x256 frames). The pattern tiles
    in both axes so adjoining slime cells merge into one homogeneous
    mass (no rounded per-cell border); the frames breathe in brightness
    and bubble size so the growth visibly pulsates while its physics
    body stays fixed at one cell."""
    size = SIZE
    s = size / float(LEGACY_SIZE)
    frames = 4
    strip = Image.new("RGBA", (size * frames, size), (0, 0, 0, 0))
    # One periodic mottling field; reused across frames for continuity.
    field = periodic_field(size, seed, 12)
    base_rgb = Image.new("RGB", (size, size), (44, 148, 58))
    # Blend a two-tone green field: dark moss <-> brighter slime.
    shade_map = []
    for i in range(256):
        t = i / 255.0
        shade_map.append((int(26 + 68 * t), int(104 + 92 * t), int(42 + 56 * t)))
    r0, g0, b0 = base_rgb.split()
    mottled = Image.merge(
        "RGB",
        (Image.eval(field, lambda v: min(255, int(26 + 68 * v / 255.0))),
         Image.eval(field, lambda v: min(255, int(104 + 92 * v / 255.0))),
         Image.eval(field, lambda v: min(255, int(42 + 56 * v / 255.0)))))
    # Gentle second-scale hue variation, also periodic.
    field2 = periodic_field(size, seed + 17, 6)
    mottled = Image.blend(mottled, Image.merge(
        "RGB",
        (Image.eval(field2, lambda v: min(255, int(40 + 50 * v / 255.0))),
         Image.eval(field2, lambda v: min(255, int(126 + 66 * v / 255.0))),
         Image.eval(field2, lambda v: min(255, int(54 + 44 * v / 255.0))))), 0.35)
    brightness = [0.90, 0.98, 1.08, 0.98]
    bubble_scale = [0.86, 0.95, 1.08, 0.95]
    for frame in range(frames):
        # Brightness pulse is applied uniformly so tile boundaries stay
        # mathematically continuous.
        factor = brightness[frame]
        rgb = Image.eval(mottled,
                         lambda v, f=factor: min(255, int(v * f)))
        tile = rgb.convert("RGBA")
        # Bubbles stay well inside the tile so they never cross the seam.
        # Draw them on a separate layer and alpha-composite: ImageDraw
        # overwrites alpha instead of blending, which would punch dark
        # holes into the opaque slime.
        layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
        bd = ImageDraw.Draw(layer)
        rng = random.Random(seed * 97 + 13)
        for _ in range(4):
            x = rng.uniform(48 * s, size - 48 * s)
            y = rng.uniform(48 * s, size - 48 * s)
            rr = rng.uniform(10.0 * s, 20.0 * s)
            bd.ellipse([x - rr, y - rr, x + rr, y + rr],
                       fill=(24, 104, 44, 90))
        for _ in range(11):
            x = rng.uniform(56 * s, size - 56 * s)
            y = rng.uniform(56 * s, size - 56 * s)
            rr = rng.uniform(5.0 * s, 13.0 * s) * bubble_scale[frame]
            bd.ellipse([x - rr, y - rr, x + rr, y + rr],
                       fill=(142, 224, 122, 150),
                       outline=(28, 98, 44, 200),
                       width=max(1, int(round(2 * s))))
            bd.ellipse([x - rr * 0.45, y - rr * 0.5,
                        x + rr * 0.08, y - rr * 0.02],
                       fill=(222, 255, 214, 210))
        tile = Image.alpha_composite(tile, layer)
        tile.putalpha(255)
        strip.paste(tile, (frame * size, 0), tile)
    strip.save(os.path.join(OUT_DIR, "amoeba.png"))
    return strip


def make_amoeba_grow(seed):
    """Amoeba growth pop: a 4-frame 64px strip where a slime blob swells
    from a small droplet to a full cell. amoeba.nim plays this once when a
    cell is newly taken by the slime, so growth animates instead of a
    square appearing."""
    size = LEGACY_SIZE
    frames = 4
    strip = Image.new("RGBA", (size * frames, size), (0, 0, 0, 0))
    scales = [0.35, 0.62, 0.88, 1.0]
    rng = random.Random(seed * 31 + 7)
    for frame in range(frames):
        sc = scales[frame]
        tile = Image.new("RGBA", (size, size), (0, 0, 0, 0))
        d = ImageDraw.Draw(tile)
        # A round blob with a slightly wobbly edge, so it reads organic and
        # not as a plain circle.
        pts = []
        for i in range(20):
            a = 2 * math.pi * i / 20.0
            wobble = 1.0 + 0.10 * math.sin(a * 3 + seed) \
                + 0.06 * math.sin(a * 5 + frame * 1.7)
            r = (size * 0.44) * sc * wobble
            pts.append((size / 2 + r * math.cos(a), size / 2 + r * math.sin(a)))
        d.polygon(pts, fill=(44, 158, 62, 255), outline=(26, 96, 40, 255))
        # Inner highlight so the blob has a lit side.
        hr = size * 0.20 * sc
        d.ellipse([size * 0.34 - hr, size * 0.32 - hr,
                   size * 0.34 + hr, size * 0.32 + hr],
                  fill=(120, 214, 108, 150))
        # A couple of bubbles that appear as it settles.
        for _ in range(int(2 * sc) + 1):
            bx = rng.uniform(size * 0.30, size * 0.70)
            by = rng.uniform(size * 0.30, size * 0.70)
            br = rng.uniform(2.0, 5.0) * sc
            d.ellipse([bx - br, by - br, bx + br, by + br],
                      fill=(180, 245, 170, 170))
        strip.paste(tile, (frame * size, 0), tile)
    strip.save(os.path.join(OUT_DIR, "amoeba_grow.png"))
    return strip


def make_bomb():
    """Collectible/plantable bomb: a dark iron ball with a lit fuse.
    One 256x256 tile (no animation; the planted bomb pulses via FX)."""
    size = SIZE
    s = size / float(LEGACY_SIZE)
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    cx = size / 2.0
    cy = size * 0.56
    r = size * 0.33
    # Body: near-black with a lighter top-left rim so it reads as a ball.
    d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=(34, 36, 44, 255),
              outline=(16, 18, 22, 255), width=max(1, int(round(3 * s))))
    d.ellipse([cx - r * 0.92, cy - r * 0.92, cx - r * 0.30, cy - r * 0.30],
              fill=(78, 84, 98, 150))
    # Highlight speck.
    d.ellipse([cx - r * 0.62, cy - r * 0.66, cx - r * 0.36, cy - r * 0.40],
              fill=(176, 186, 205, 190))
    # Cap on top.
    d.rectangle([cx - r * 0.20, cy - r * 1.14, cx + r * 0.20, cy - r * 0.92],
                fill=(120, 96, 60, 255))
    # Fuse: a short curve with a spark at the end.
    fx = cx + r * 0.55
    fy = cy - r * 1.25
    d.line([(cx, cy - r * 1.10), (cx + r * 0.25, cy - r * 1.45),
            (fx, fy)], fill=(150, 122, 70, 255), width=max(1, int(round(4 * s))))
    d.ellipse([fx - 6 * s, fy - 6 * s, fx + 6 * s, fy + 6 * s],
              fill=(255, 214, 90, 255), outline=(255, 140, 40, 255),
              width=max(1, int(round(2 * s))))
    img.save(os.path.join(OUT_DIR, "bomb.png"))
    return img


def make_dirt(seed):
    """Organic sand block, full bleed; several pebbles per tile so even
    small 8px blocks read as granular."""
    r = random.Random(seed)
    size = SIZE
    s = size / float(LEGACY_SIZE)
    base = radial_shade(size, (196, 138, 62), strength=0.42,
                        center=(0.5, 0.5))
    noise = block_noise(size, 34)
    base = Image.blend(base, noise, 0.18)
    d = ImageDraw.Draw(base)
    # many tiny pebbles
    for _ in range(34):
        x = r.uniform(3 * s, size - 3 * s)
        y = r.uniform(3 * s, size - 3 * s)
        rr = r.uniform(1.1 * s, 2.4 * s)
        shade = r.choice([(150, 102, 46), (170, 120, 55),
                          (215, 160, 85), (130, 92, 45), (190, 140, 70)])
        d.ellipse([x - rr, y - rr, x + rr, y + rr], fill=shade)
    # a few bigger stones
    for _ in range(4):
        x = r.uniform(6 * s, size - 6 * s)
        y = r.uniform(6 * s, size - 6 * s)
        rr = r.uniform(2.6 * s, 4.2 * s)
        shade = r.choice([(142, 96, 44), (162, 114, 52), (205, 152, 80)])
        d.ellipse([x - rr, y - rr, x + rr, y + rr], fill=shade)
        d.ellipse([x - rr * 0.4, y - rr * 0.45, x + rr * 0.2, y + rr * 0.1],
                  fill=(232, 190, 120))
    # subtle darker blotches
    blot = Image.new("RGB", (size, size), (0, 0, 0))
    bd = ImageDraw.Draw(blot)
    for _ in range(3):
        x = r.uniform(0, size)
        y = r.uniform(0, size)
        rr = r.uniform(7 * s, 14 * s)
        bd.ellipse([x - rr, y - rr, x + rr, y + rr],
                   fill=(r.randint(6, 22),) * 3)
    blot = blot.filter(ImageFilter.GaussianBlur(7 * s))
    base = Image.blend(base, blot, 0.22)
    base = base.filter(ImageFilter.GaussianBlur(0.5 * s))
    base.convert("RGBA").save(os.path.join(OUT_DIR, "dirt.png"))
    return base


def make_firefly(name, body_rgb, wing_rgb, seed):
    """Glowing winged critter, drawn as a 4-frame horizontal animation
    strip: the wings spread, beat half-way, fold down and beat half-way
    again so ORX can loop it while the creature flies. Drawn large in the
    canvas so the critter reads clearly at game scale."""
    r = random.Random(seed)
    size = SIZE
    s = size / float(LEGACY_SIZE)
    frames = 4
    # Wing openness per frame: open, mid, folded, mid (a loopable flap).
    lifts = [1.0, 0.55, 0.1, 0.55]
    strip = Image.new("RGBA", (size * frames, size), (0, 0, 0, 0))
    for frame, lift in enumerate(lifts):
        img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
        cx, cy = size / 2, size / 2 + (frame % 2) * 1.0 * s

        glow = Image.new("L", (size, size), 0)
        ImageDraw.Draw(glow).ellipse([2 * s, 2 * s, size - 2 * s, size - 2 * s],
                                     fill=90)
        glow = glow.filter(ImageFilter.GaussianBlur(6 * s))
        glow_img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
        glow_img.paste(Image.new("RGB", (size, size), body_rgb), (0, 0),
                       glow)
        img.paste(glow_img, (0, 0), glow)

        d = ImageDraw.Draw(img)
        # two big wings: vertical spread and reach follow the flap phase
        top_y = cy - 4 * s - 14.0 * s * lift
        outer_y = cy + 4 * s - 6.0 * s * lift
        reach = (20.0 + 10.0 * lift) * s
        for sx in (-1, 1):
            wpts = [(cx, cy - 4 * s),
                    (cx + sx * reach, top_y),
                    (cx + sx * (reach - 2.0 * s), outer_y),
                    (cx, cy + 8 * s)]
            d.polygon(wpts, fill=wing_rgb + (170,),
                      outline=(20, 20, 40, 255))
        # body
        d.ellipse([cx - 13 * s, cy - 13 * s, cx + 13 * s, cy + 13 * s],
                  fill=body_rgb + (255,), outline=(25, 25, 45, 255))
        d.ellipse([cx - 5 * s, cy - 5 * s, cx + 5 * s, cy + 5 * s],
                  fill=(255, 255, 255, 255))
        # eyes
        d.ellipse([cx - 8 * s, cy - 9 * s, cx - 2 * s, cy - 3 * s],
                  fill=(10, 10, 25, 255))
        d.ellipse([cx + 2 * s, cy - 9 * s, cx + 8 * s, cy - 3 * s],
                  fill=(10, 10, 25, 255))
        strip.paste(img, (frame * size, 0), img)
    strip.save(os.path.join(OUT_DIR, f"{name}.png"))
    return strip


def miner(slot, action, frame):
    """Paint a 96x96 animation frame natively, at 4x supersampling for
    smooth silhouettes. The legacy layout is expressed on a 24-unit grid
    scaled by 4, so every proportion (helmet, face, boots, lamp) matches
    the original miner while staying crisp at 1080p/4K."""
    shell, rim, suit = [
        ('#ffbe1d', '#de610e', '#ff7825'),
        ('#ff4136', '#961523', '#4188e8'),
        ('#24edd8', '#09858c', '#ed8138'),
        ('#e3edf8', '#77889e', '#ffb522'),
    ][slot]
    ink = '#161424'
    metal = slot == 3
    ss = MINER_SUPERSAMPLE
    size = MINER_SIZE * ss
    k = size / 96.0            # layout units were authored on a 96 grid
    tile = Image.new('RGBA', (size, size))
    d = ImageDraw.Draw(tile)

    def sc(*values):
        return [v * k for v in values]

    def oval(box, color, edge=None, width=5):
        d.ellipse(sc(*box), fill=color, outline=edge,
                  width=max(1, int(round(width * k))))

    def line(points, color, width=4):
        d.line(sc(*[c for pt in points for c in pt]), fill=color,
               width=max(1, int(round(width * k))),
               joint="curve")

    # A 4-frame run cycle: the stride swings -1 -> 0 -> +1 -> 0 so the
    # legs pass through a neutral pose instead of snapping left/right,
    # and the body only bobs on the two extreme frames.
    if action == 'run':
        # Legs swing through 4 distinct poses (left forward, passing, right
        # forward, passing) and the arms run half a cycle behind them, so
        # every frame of the cycle looks different instead of two poses
        # repeated with a bob.
        stride = [-1, 0, 1, 0][frame % 4]
        arm = [0, 1, 0, -1][frame % 4]
        bob = [0, 3, 0, 3][frame % 4]
    else:
        stride = 0
        arm = 0
        bob = (frame % 2) * 3

    # --- body -----------------------------------------------------------
    boot_rgb = '#5f6878' if metal else '#634039'
    glove_rgb = '#a2adbc' if metal else '#ad592d'
    for side in (-1, 1):
        x = 48 + side * (14 + stride * 6)
        y = 76 - max(0, stride * side * 7)
        oval((x-15, y, x+15, y+18), boot_rgb, ink)
    oval((20, 45, 76, 86), suit, ink)
    d.rectangle(sc(25, 72, 71, 79), fill=ink)
    d.rectangle(sc(42, 71, 54, 80), fill='#ffc845')

    hair = '#c9551a'
    hair_hi = '#f08a3c'

    # Ruby's hair goes behind the head and shoulders so she reads as a
    # girl from the silhouette alone: a broad mass down both sides plus a
    # side ponytail sweeping out to the right (the crew art's ginger
    # ponytail).
    if slot == 2:
        oval((8, 34 + bob, 88, 84 + bob), hair, ink, width=5)
        oval((74, 40 + bob, 97, 78 + bob), hair, ink, width=5)
        oval((80, 48 + bob, 92, 74 + bob), hair_hi, hair, width=3)
        oval((6, 52 + bob, 26, 82 + bob), hair, ink, width=5)
        oval((70, 52 + bob, 90, 82 + bob), hair, ink, width=5)

    for side in (-1, 1):
        x = 48 + side * 31
        # Arms lead/lag the legs by a quarter cycle (the `arm` phase), so
        # the running pose is never symmetric.
        y = 66 + (stride - arm) * side * 9
        oval((x-13, y-12, x+13, y+12), glove_rgb, ink)

    # --- head -----------------------------------------------------------
    face_rgb = '#c9d5e4' if metal else '#ffba81'
    oval((12, 12 + bob, 84, 68 + bob), face_rgb, ink, width=5)

    # Gus: big bushy beard hanging from the cheeks past the chin, with a
    # moustache. It starts below the eyes (y=48) so the face stays
    # readable, and is drawn before the eyes/mouth.
    if slot == 1:
        # chin beard: a tapered mass on the lower face only, so the blue
        # suit and the arm line stay visible under it
        oval((22, 50 + bob, 74, 78 + bob), '#7a5230', ink, width=5)
        oval((30, 56 + bob, 66, 74 + bob), '#a06f42', '#7a5230', width=3)
        # stray beard tufts
        line([(32, 66 + bob), (30, 74 + bob)], '#5d3c20', width=4)
        line([(64, 66 + bob), (66, 74 + bob)], '#5d3c20', width=4)
        line([(48, 68 + bob), (48, 76 + bob)], '#5d3c20', width=4)
        # moustache lobes tucked under the nose, clear of the eyes
        oval((33, 51 + bob, 48, 58 + bob), '#5d3c20', ink, width=3)
        oval((48, 51 + bob, 63, 58 + bob), '#5d3c20', ink, width=3)

    # Ruby: fresh locks over the cheeks framing the face, so the hair
    # shows at the front too, and a fringe under the brim.
    if slot == 2:
        oval((8, 36 + bob, 24, 74 + bob), hair, ink, width=4)
        oval((72, 36 + bob, 88, 74 + bob), hair, ink, width=4)
        oval((11, 42 + bob, 19, 64 + bob), hair_hi, hair, width=2)
        oval((75, 42 + bob, 83, 64 + bob), hair_hi, hair, width=2)
        d.pieslice(sc(20, 24 + bob, 76, 42 + bob), 0, 180, fill=hair,
                   outline=ink, width=max(1, int(round(3 * k))))

    # eyes ---------------------------------------------------------------
    eye_centers = (36, 60)
    for x in eye_centers:
        if metal:
            # glowing cyan robot eyes inside a dark socket ring
            oval((x-7, 38 + bob, x+7, 53 + bob), ink, width=4)
            oval((x-5, 40 + bob, x+5, 51 + bob), '#2aeaff', width=3)
            oval((x-3, 41 + bob, x, 44 + bob), 'white', width=1)
        elif slot == 2:
            oval((x-6, 39 + bob, x+6, 52 + bob), ink, width=5)
            oval((x-4, 40 + bob, x+3, 46 + bob), 'white', width=1)
            side = -1 if x < 48 else 1
            line([(x + side * 6, 41 + bob), (x + side * 10, 37 + bob)],
                 ink, width=3)
            line([(x + side * 6, 44 + bob), (x + side * 11, 42 + bob)],
                 ink, width=3)
        else:
            oval((x-6, 39 + bob, x+6, 52 + bob), ink, width=5)
            oval((x-4, 40 + bob, x+2, 45 + bob), 'white', width=1)

    # mouth / cheeks -----------------------------------------------------
    if slot == 0:
        d.arc(sc(39, 52 + bob, 57, 63 + bob), 10, 170, fill='white',
              width=max(1, int(round(3 * k))))
    elif slot == 2:
        # smiling pink lips + rosy cheeks make Ruby read as a girl
        oval((42, 54 + bob, 54, 63 + bob), '#e8556e', '#a02238', width=3)
        oval((26, 50 + bob, 34, 56 + bob), '#ff9aa2', width=1)
        oval((62, 50 + bob, 70, 56 + bob), '#ff9aa2', width=1)
        d.arc(sc(43, 55 + bob, 53, 62 + bob), 20, 160, fill='white',
              width=max(1, int(round(2 * k))))
    elif metal:
        # robot speaker grille mouth and small cheek rivets
        for gx in (42, 48, 54):
            d.rectangle(sc(gx - 1.5, 56 + bob, gx + 1.5, 63 + bob),
                        fill=ink)
        oval((22, 52 + bob, 27, 57 + bob), '#7d8b9e', width=2)
        oval((69, 52 + bob, 74, 57 + bob), '#7d8b9e', width=2)

    # --- helmet ---------------------------------------------------------
    d.pieslice(sc(8, 1 + bob, 88, 65 + bob), 180, 360, fill=shell, outline=ink,
               width=max(1, int(round(5 * k))))
    d.arc(sc(15, 8 + bob, 79, 57 + bob), 198, 250, fill='#fff3a9',
          width=max(1, int(round(5 * k))))
    d.rounded_rectangle(sc(3, 25 + bob, 93, 39 + bob),
                        radius=int(round(7 * k)), fill=rim, outline=ink,
                        width=max(1, int(round(4 * k))))
    oval((33, 3 + bob, 63, 34 + bob), '#fff086', ink)
    oval((41, 10 + bob, 55, 24 + bob), 'white', width=1)
    tile = tile.resize((MINER_SIZE, MINER_SIZE), Image.Resampling.LANCZOS)
    return add_pickaxe(tile, frame) if action == 'dig' else tile


def make_hero_strips():
    for slot, suffix in enumerate(['', '2', '3', '4']):
        for action, count in [('idle', 2), ('run', 4), ('dig', 3)]:
            strip = Image.new('RGBA', (MINER_SIZE * count, MINER_SIZE))
            for i in range(count):
                strip.paste(miner(slot, action, i), (MINER_SIZE*i, 0))
            strip.save(os.path.join(OUT_DIR, f'{action}{suffix}.png'))


def make_sfx():
    """Synthesizes the creature explosion sounds as 16-bit mono WAVs:
    a low rumbling blast when a firefly pops, and a bright glassy
    shatter when a butterfly bursts into diamonds."""
    import wave
    import struct
    rnd = random.Random(1234)
    rate = 22050

    def write(name, samples):
        frames = bytearray()
        for value in samples:
            clamped = max(-1.0, min(1.0, value))
            frames += struct.pack('<h', int(clamped * 32767))
        with wave.open(os.path.join(SOUND_DIR, name + ".wav"), 'wb') as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(rate)
            w.writeframes(bytes(frames))

    # Explosion: decaying noise burst plus a falling sub rumble.
    dur = 0.55
    n = int(rate * dur)
    samples = []
    low = 0.0
    for i in range(n):
        t = i / rate
        env = math.exp(-6.0 * t) * min(1.0, t / 0.005)
        noise = rnd.uniform(-1.0, 1.0)
        # one-pole low-pass to take the fizz off the noise
        low = low + (noise - low) * 0.35
        rumble = math.sin(2 * math.pi * (90.0 - 70.0 * t / dur) * t)
        samples.append(env * (0.55 * low + 0.35 * rumble))
    write("explode", samples)

    # Glass shatter: a handful of fast-decaying high pings, staggered,
    # each with a little inharmonic partner so it reads as crystal.
    dur = 0.45
    n = int(rate * dur)
    samples = [0.0] * n
    for k in range(9):
        start = int(rate * (0.0 + rnd.uniform(0.0, 0.08)))
        freq = rnd.uniform(1800.0, 5200.0)
        length = int(rate * rnd.uniform(0.10, 0.28))
        amp = rnd.uniform(0.16, 0.34)
        for i in range(length):
            if start + i >= n:
                break
            t = i / rate
            env = math.exp(-28.0 * t) * min(1.0, t / 0.002)
            tone = math.sin(2 * math.pi * freq * t)
            shimmer = 0.4 * math.sin(2 * math.pi * freq * 2.71 * t)
            samples[start + i] += amp * env * (tone + shimmer) * 0.5
    write("glass", samples)
    print("wrote explosion sounds")


def make_rock_sounds():
    """Synthesizes heavy rocky impact sounds as 16-bit mono WAVs (CC0,
    deterministic):
    - rock_land.wav, rock_land2.wav, rock_land3.wav: three variations of
      medium boulder landings (low thump + rubble grit, different pitch,
      duration, noise balance) so frequent mid-sized rocks do not repeat
      the same sample
    - rock_heavy.wav: huge/big boulder impact (deeper boom, longer tail)
    - crystal_clink.wav: bright glassy clink for diamond contacts
    Replaces the Kenney land.ogg click, which was too thin to read as a
    heavy boulder landing under the music."""
    import wave
    import struct
    rnd = random.Random(4242)
    rate = 22050

    def write(name, samples):
        frames = bytearray()
        for value in samples:
            clamped = max(-1.0, min(1.0, value))
            frames += struct.pack('<h', int(clamped * 32767))
        with wave.open(os.path.join(SOUND_DIR, name + ".wav"), 'wb') as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(rate)
            w.writeframes(bytes(frames))

    def thud(dur, f_start, f_end, sub_gain, noise_gain, grit_gain):
        n = int(rate * dur)
        samples = []
        low = 0.0
        low2 = 0.0
        for i in range(n):
            t = i / rate
            frac = t / dur
            # Pitch drops as the rock settles (sine sweep), fast attack.
            freq = f_start + (f_end - f_start) * min(1.0, frac * 2.2)
            body = math.sin(2 * math.pi * freq * t)
            sub = math.sin(2 * math.pi * (freq * 0.5) * t)
            env_body = math.exp(-7.0 * t) * min(1.0, t / 0.004)
            env_sub = math.exp(-4.5 * t) * min(1.0, t / 0.006)
            # Rubble: noise through a two-pole lowpass + a short bright
            # crackle right at the impact instant.
            noise = rnd.uniform(-1.0, 1.0)
            low += (noise - low) * 0.22
            low2 += (low - low2) * 0.22
            env_noise = math.exp(-11.0 * t) * min(1.0, t / 0.002)
            crack_env = math.exp(-55.0 * t)
            crack = (noise - low) * crack_env
            v = (0.62 * body * env_body +
                 sub_gain * sub * env_sub +
                 noise_gain * low2 * env_noise +
                 grit_gain * crack * 0.35)
            # Short tail fade to zero to avoid a click at the end.
            if frac > 0.85:
                v *= max(0.0, (1.0 - frac) / 0.15)
            samples.append(v)
        return samples

    # Medium boulder landings: three audible thumps with grit, varied in
    # pitch, length and noise balance to avoid a machine-gun repetition.
    write("rock_land", thud(0.34, 120.0, 58.0, 0.30, 0.85, 0.55))
    write("rock_land2", thud(0.28, 146.0, 70.0, 0.24, 0.95, 0.72))
    write("rock_land3", thud(0.40, 103.0, 47.0, 0.38, 0.72, 0.44))
    # Heavy (big/huge) impact: deeper and longer.
    write("rock_heavy", thud(0.62, 78.0, 34.0, 0.55, 1.15, 0.70))

    # Crystal clink: three fast-decaying high inharmonic pings.
    dur = 0.24
    n = int(rate * dur)
    samples = [0.0] * n
    for k in range(3):
        start = int(rate * rnd.uniform(0.0, 0.012))
        freq = rnd.uniform(2300.0, 3900.0)
        length = int(rate * rnd.uniform(0.10, 0.20))
        amp = rnd.uniform(0.22, 0.38)
        for i in range(length):
            if start + i >= n:
                break
            t = i / rate
            env = math.exp(-30.0 * t) * min(1.0, t / 0.0015)
            tone = math.sin(2 * math.pi * freq * t)
            shimmer = 0.45 * math.sin(2 * math.pi * freq * 2.76 * t)
            samples[start + i] += amp * env * (tone + shimmer) * 0.5
    write("crystal_clink", samples)
    print("wrote rock impact sounds")


def make_beeps():
    """Synthesizes the countdown beeps as 16-bit mono WAVs: a short
    880Hz 'beep' and the long 660Hz final 'BEEEEP'."""
    import wave
    import struct
    rate = 22050

    def tone(freq, dur, vol=0.5):
        n = int(rate * dur)
        frames = bytearray()
        for i in range(n):
            t = i / rate
            # quick attack, gentle release - no clicks
            env = min(1.0, t / 0.01, (dur - t) / 0.03)
            sample = int(vol * 32767 * env * math.sin(2 * math.pi * freq * t))
            frames += struct.pack('<h', sample)
        return bytes(frames)

    for name, freq, dur in (("beep", 880.0, 0.12), ("beep_go", 660.0, 0.7)):
        with wave.open(os.path.join(SOUND_DIR, name + ".wav"), 'wb') as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(rate)
            w.writeframes(tone(freq, dur))
    print("wrote beep sounds")


def add_pickaxe(tile, step):
    """Draws a clearly visible swinging pickaxe on the miner's right side:
    step 0 raises it, step 1 swings it level, step 2 strikes down. All
    coordinates are in the 96px frame space and stay inside the frame so
    the pickaxe works at the 30px in-game sprite size too (the old 24-unit
    grid math pushed the head off-canvas and the handle covered the face)."""
    d = ImageDraw.Draw(tile)
    k = MINER_SIZE / 96.0
    # (grip, handle tip, head end 1, head end 2) per swing step
    poses = [
        ((70, 70), (82, 44), (74, 42), (92, 46)),   # raised
        ((70, 70), (84, 62), (78, 52), (92, 72)),   # level swing
        ((70, 72), (80, 88), (74, 92), (90, 84)),   # strike down
    ]
    (px, py), (hx, hy), c1, c2 = poses[step]

    def stroke(points, color, width):
        d.line([(x * k, y * k) for x, y in points], fill=color,
               width=max(1, int(round(width * k))), joint="curve")

    # handle: dark outline, brown shaft, lighter core
    stroke([(px, py), (hx, hy)], (28, 18, 10, 255), 12)
    stroke([(px, py), (hx, hy)], (128, 80, 32, 255), 9)
    stroke([(px, py), (hx, hy)], (184, 126, 62, 255), 3)
    # pick head: dark silhouette, steel body, bright edge
    stroke([c1, (hx, hy), c2], (24, 24, 32, 255), 15)
    stroke([c1, (hx, hy), c2], (196, 206, 216, 255), 10)
    stroke([c1, (hx, hy), c2], (250, 252, 255, 255), 3)
    # sparkle at the working tip
    ex, ey = c2
    r = 4.0 * k
    d.ellipse([ex * k - r, ey * k - r, ex * k + r, ey * k + r],
              fill=(255, 255, 230, 255))
    return tile


def make_wall():
    """High-resolution redraw of the classic brick wall motif: a rounded
    red brick block with grey mortar courses and a bright rim."""
    ss = 4
    size = SIZE * ss
    k = size / float(LEGACY_SIZE)
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    rim = max(1, int(round(2 * k)))
    # bright rim + red brick body, rounded like the original tile
    d.rounded_rectangle([0, 0, size - 1, size - 1],
                        radius=int(round(10 * k)),
                        fill=(255, 83, 66, 255))
    d.rounded_rectangle([rim, rim, size - 1 - rim, size - 1 - rim],
                        radius=int(round(8 * k)),
                        fill=(205, 67, 52, 255))
    # mortar courses: full-width rows plus staggered vertical joints
    mortar = (129, 154, 156, 255)
    dark = (117, 140, 142, 255)
    mw = max(1, int(round(2 * k)))
    rows = [16, 32, 48]
    for y in rows:
        d.rectangle([0, y * k, size - 1, (y + 2) * k - 1], fill=mortar)
        d.rectangle([0, (y + 1.4) * k, size - 1, (y + 2) * k - 1],
                    fill=dark)
    for x in (16, 48):
        for y0, y1 in ((0, 16), (32, 48)):
            d.rectangle([x * k, y0 * k, (x + 2) * k - 1, y1 * k - 1],
                        fill=mortar)
            d.rectangle([(x + 1.4) * k, y0 * k, (x + 2) * k - 1, y1 * k - 1],
                        fill=dark)
    for y0, y1 in ((18, 32), (50, 64)):
        x = 32
        d.rectangle([x * k, y0 * k, (x + 2) * k - 1, y1 * k - 1],
                    fill=mortar)
        d.rectangle([(x + 1.4) * k, y0 * k, (x + 2) * k - 1, y1 * k - 1],
                    fill=dark)
    img = img.resize((SIZE, SIZE), Image.Resampling.LANCZOS)
    img.save(os.path.join(OUT_DIR, "wall.png"))
    return img


def make_exit():
    """High-resolution redraw of the green exit hatch: rounded frame, a
    cross-braced upper grate and a dark lower hatch panel."""
    ss = 4
    size = SIZE * ss
    k = size / float(LEGACY_SIZE)
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    bright = (51, 226, 125, 255)
    body = (46, 204, 113, 255)
    d.rounded_rectangle([0, 0, size - 1, size - 1],
                        radius=int(round(6 * k)), fill=bright)
    d.rounded_rectangle([2 * k, 2 * k, size - 1 - 2 * k, size - 1 - 2 * k],
                        radius=int(round(4 * k)), fill=body)
    # upper grate: lighter panel with a darker diamond cross-brace
    grate = (40, 180, 98, 255)
    brace = (33, 152, 83, 255)
    panel = [9 * k, 5 * k, 54 * k, 34 * k]
    d.rectangle(panel, fill=grate)
    bw = max(1, int(round(2.4 * k)))
    d.line([(panel[0], panel[1]), (panel[2], panel[3])],
           fill=brace, width=bw)
    d.line([(panel[2], panel[1]), (panel[0], panel[3])],
           fill=brace, width=bw)
    mid_x = (panel[0] + panel[2]) * 0.5
    d.line([(panel[0], (panel[1] + panel[3]) * 0.5),
            (mid_x, panel[1]),
            (panel[2], (panel[1] + panel[3]) * 0.5),
            (mid_x, panel[3]),
            (panel[0], (panel[1] + panel[3]) * 0.5)],
           fill=brace, width=bw, joint="curve")
    # separator band and lower hatch
    d.rectangle([2 * k, 37 * k, size - 1 - 2 * k, 39 * k],
                fill=(67, 209, 127, 255))
    d.rectangle([7 * k, 40 * k, 56 * k, size - 1 - 2 * k],
                fill=(41, 183, 101, 255))
    d.rectangle([12 * k, 43 * k, 51 * k, 57 * k], fill=(29, 136, 74, 255))
    img = img.resize((SIZE, SIZE), Image.Resampling.LANCZOS)
    img.save(os.path.join(OUT_DIR, "exit.png"))
    return img


def make_miners_preview():
    """Preview sheet of all four miners' strips at 2x, saved under
    assets/ (documentation only; the game loads data/texture)."""
    cell = MINER_SIZE * 2
    actions = [('idle', 2), ('run', 2), ('dig', 3)]
    sheet = Image.new("RGBA", (cell * 7, cell * 4), (20, 20, 30, 255))
    for slot in range(4):
        x = 0
        for action, count in actions:
            for i in range(count):
                frame = miner(slot, action, i)
                frame = frame.resize((cell, cell), Image.Resampling.NEAREST)
                sheet.paste(frame, (x, slot * cell), frame)
                x += cell
    out = os.path.join(os.path.dirname(__file__), "..", "assets")
    os.makedirs(out, exist_ok=True)
    sheet.save(os.path.join(out, "miners.png"))
    return sheet


def make_menu_art():
    """Derives the start-screen art from the supplied crew/logo assets:
    four 512x512 crew portraits (crew_finn/gus/ruby/ottoe.png) and a
    900x300 logo (logo.png), saved in data/texture for the game."""
    sources = [
        ("crew_finn.png", "assets/crew/dynamo-ready.png"),
        ("crew_gus.png", "assets/crew/pit-bull-ready.png"),
        ("crew_ruby.png", "assets/crew/rookie-ready.png"),
        ("crew_ottoe.png", "assets/crew/dirt-bot-wave.png"),
    ]
    root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
    for out_name, rel_src in sources:
        im = Image.open(os.path.join(root, rel_src)).convert("RGBA")
        im.thumbnail((512, 512), Image.Resampling.LANCZOS)
        canvas = Image.new("RGBA", (512, 512), (0, 0, 0, 0))
        canvas.paste(im, ((512 - im.width) // 2, (512 - im.height) // 2), im)
        canvas.save(os.path.join(OUT_DIR, out_name))
    logo = Image.open(os.path.join(root, "assets/logos/rockrun-mine-sign.png")).convert("RGBA")
    logo.thumbnail((900, 300), Image.Resampling.LANCZOS)
    canvas = Image.new("RGBA", (900, 300), (0, 0, 0, 0))
    canvas.paste(logo, ((900 - logo.width) // 2, (300 - logo.height) // 2), logo)
    canvas.save(os.path.join(OUT_DIR, "logo.png"))


def make_icon():
    """512x512 app icon: a boulder with a gem, on a dark cave backdrop."""
    size = 512
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    # rounded backdrop
    d.rounded_rectangle([8, 8, size - 8, size - 8], radius=90,
                        fill=(18, 20, 30, 255))
    # cave sand hint at the bottom
    d.rounded_rectangle([40, 360, 472, 460], radius=40,
                        fill=(120, 84, 46, 255))
    # boulder: irregular polygon with facets
    cx, cy, r = 210, 260, 150
    pts = [(cx + r * math.cos(a), cy + r * math.sin(a))
           for a in [i * 2 * math.pi / 10 for i in range(10)]]
    d.polygon(pts, fill=(150, 138, 120, 255), outline=(70, 60, 50, 255))
    # boulder facets
    d.polygon([(cx - 60, cy - 70), (cx + 40, cy - 100), (cx + 80, cy - 20),
               (cx - 10, cy + 10)], fill=(120, 108, 92, 255))
    d.polygon([(cx + 10, cy + 20), (cx + 110, cy - 10), (cx + 90, cy + 90),
               (cx + 20, cy + 80)], fill=(96, 84, 70, 255))
    d.ellipse([cx - 70, cy - 110, cx + 30, cy - 60], fill=(190, 182, 165, 255))
    # gem sticking out of the sand
    gx, gy = 330, 310
    d.polygon([(gx, gy - 70), (gx + 70, gy - 40), (gx + 55, gy + 30),
               (gx - 55, gy + 30), (gx - 70, gy - 40)], fill=(60, 210, 240, 255))
    d.polygon([(gx, gy - 70), (gx, gy + 30), (gx - 55, gy + 30),
               (gx - 70, gy - 40)], fill=(40, 160, 220, 255))
    d.polygon([(gx, gy - 70), (gx + 70, gy - 40), (gx + 55, gy + 30),
               (gx, gy + 30)], fill=(90, 230, 250, 255))
    d.polygon([(gx, gy - 70), (gx, gy + 30)], fill=(200, 250, 255, 255))
    d.ellipse([gx - 12, gy - 58, gx + 10, gy - 40], fill=(240, 255, 255, 255))
    out = os.path.join(os.path.dirname(__file__), "..", "assets")
    os.makedirs(out, exist_ok=True)
    img.save(os.path.join(out, "rockrun.png"))
    return img


if __name__ == "__main__":
    # Blobs are drawn slightly larger than the canvas so the rock fills it
    # nearly edge to edge: the visible rock then matches the physics
    # sphere, keeping the same on-screen footprint at every resolution.
    make_boulder("boulder_small", 1.06, 11)
    make_boulder("boulder", 1.06, 23)
    make_boulder("boulder_big", 1.06, 41)
    make_icon()
    make_diamond(5)
    make_dirt(3)
    make_wall()
    make_exit()
    make_steel()
    make_amoeba(9)
    make_amoeba_grow(9)
    make_bomb()
    make_menu_art()
    # Fireflies: teal wall-hugger (turns right) and purple butterfly
    # (turns left).
    make_firefly("firefly", (90, 235, 225), (40, 190, 210), 51)
    make_firefly("butterfly", (225, 95, 235), (160, 60, 190), 77)
    make_hero_strips()
    make_miners_preview()
    make_beeps()
    make_rock_sounds()
    make_sfx()
    print("wrote textures")
