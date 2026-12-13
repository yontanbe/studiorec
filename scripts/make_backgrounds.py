#!/usr/bin/env python3
"""Generates the bundled virtual-background images into assets/backgrounds/.

Procedural, license-free (no stock photos): soft studio scenes rendered with
Pillow + numpy, deliberately blurred like a shallow depth-of-field photo so the
speaker stays the focus.   Usage: python3 scripts/make_backgrounds.py
"""
import math
import random
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

W, H = 1920, 1080
OUT = Path(__file__).resolve().parent.parent / "assets" / "backgrounds"


def gradient(top, bottom, angle=0.0):
    ys, xs = np.mgrid[0:H, 0:W].astype(np.float32)
    t = (ys * math.cos(angle) + xs * math.sin(angle))
    t = (t - t.min()) / (t.max() - t.min())
    top, bottom = np.array(top, np.float32), np.array(bottom, np.float32)
    arr = top[None, None, :] * (1 - t[..., None]) + bottom[None, None, :] * t[..., None]
    return Image.fromarray(arr.clip(0, 255).astype(np.uint8), "RGB")


def vignette(img, strength=0.45):
    ys, xs = np.mgrid[0:H, 0:W].astype(np.float32)
    d = np.sqrt(((xs - W / 2) / (W / 2)) ** 2 + ((ys - H / 2) / (H / 2)) ** 2)
    m = 1 - strength * np.clip(d - 0.35, 0, 1) ** 1.5
    arr = np.asarray(img, np.float32) * m[..., None]
    return Image.fromarray(arr.clip(0, 255).astype(np.uint8), "RGB")


def grain(img, amount=4.0, seed=1):
    rng = np.random.default_rng(seed)
    n = rng.normal(0, amount, (H, W, 1)).astype(np.float32)
    arr = np.asarray(img, np.float32) + n
    return Image.fromarray(arr.clip(0, 255).astype(np.uint8), "RGB")


def glow(layer_fn, blur, intensity=1.0):
    """Draw on an RGBA layer, blur it, return it for additive compositing."""
    layer = Image.new("RGB", (W, H), (0, 0, 0))
    layer_fn(ImageDraw.Draw(layer))
    layer = layer.filter(ImageFilter.GaussianBlur(blur))
    return np.asarray(layer, np.float32) * intensity


def add(img, *layers):
    arr = np.asarray(img, np.float32)
    for l in layers:
        arr = arr + l
    return Image.fromarray(arr.clip(0, 255).astype(np.uint8), "RGB")


def bokeh(colors, count, rmin, rmax, seed, alpha=0.55, blur=3):
    rng = random.Random(seed)
    layer = Image.new("RGB", (W, H), (0, 0, 0))
    d = ImageDraw.Draw(layer)
    for _ in range(count):
        r = rng.randint(rmin, rmax)
        x, y = rng.randint(-r, W + r), rng.randint(-r, H + r)
        c = rng.choice(colors)
        k = rng.uniform(0.35, 1.0) * alpha
        col = tuple(int(v * k) for v in c)
        d.ellipse([x - r, y - r, x + r, y + r], fill=col)
        d.ellipse([x - r, y - r, x + r, y + r], outline=tuple(min(255, int(v * 1.5)) for v in col), width=2)
    return np.asarray(layer.filter(ImageFilter.GaussianBlur(blur)), np.float32)


def save(img, name):
    OUT.mkdir(parents=True, exist_ok=True)
    img = grain(vignette(img), 3.0)
    img.save(OUT / f"{name}.jpg", quality=90, optimize=True, progressive=True)
    print("wrote", OUT / f"{name}.jpg")


# 1 ─────────────────────────────────────────────── warm bokeh studio
def warm_bokeh():
    base = gradient((38, 26, 30), (14, 10, 16), 0.3)
    save(add(base, bokeh([(255, 190, 110), (255, 140, 80), (255, 220, 160), (210, 110, 90)], 70, 30, 110, 11)), "warm-bokeh")


# 2 ─────────────────────────────────────────────── podcast studio panels + neon
def podcast_panels():
    img = gradient((20, 22, 30), (8, 9, 14))
    d = ImageDraw.Draw(img)
    slat = 58
    for i, x in enumerate(range(0, W, slat)):
        shade = 26 + (i % 2) * 10
        d.rectangle([x, 0, x + slat - 6, H * 0.78], fill=(shade, shade + 2, shade + 10))
    d.rectangle([0, int(H * 0.78), W, H], fill=(12, 12, 16))
    img = img.filter(ImageFilter.GaussianBlur(5))
    neon = glow(lambda g: (g.rectangle([int(W * .12), int(H * .12), int(W * .13), int(H * .70)], fill=(110, 90, 255)),
                           g.rectangle([int(W * .87), int(H * .12), int(W * .88), int(H * .70)], fill=(255, 70, 160))), 60, 1.4)
    save(add(img, neon), "podcast-studio")


# 3 ─────────────────────────────────────────────── bookshelf, blurred
def bookshelf():
    rng = random.Random(7)
    img = gradient((70, 48, 34), (38, 26, 20))
    d = ImageDraw.Draw(img)
    shelf_h = H // 4
    palette = [(120, 60, 50), (60, 80, 110), (150, 120, 70), (70, 100, 80), (110, 90, 120), (170, 150, 120), (50, 55, 70)]
    for row in range(4):
        y0 = row * shelf_h + 14
        x = 0
        while x < W:
            w = rng.randint(24, 62)
            h = rng.randint(int(shelf_h * .55), shelf_h - 26)
            d.rectangle([x, y0 + shelf_h - 26 - h, x + w - 3, y0 + shelf_h - 26], fill=rng.choice(palette))
            x += w
        d.rectangle([0, y0 + shelf_h - 26, W, y0 + shelf_h - 12], fill=(30, 20, 14))
    img = img.filter(ImageFilter.GaussianBlur(14))
    lamp = glow(lambda g: g.ellipse([W * .70, H * .08, W * .86, H * .36], fill=(255, 190, 110)), 90, .9)
    save(add(img, lamp), "bookshelf")


# 4 ─────────────────────────────────────────────── bright modern office window light
def window_light():
    img = gradient((228, 232, 238), (178, 186, 198), 0.2)
    beams = glow(lambda g: [g.polygon([(x, 0), (x + 150, 0), (x + 650, H), (x + 330, H)], fill=(255, 245, 225))
                            for x in (-100, 360, 820, 1280)], 40, .34)
    d_img = img.copy()
    d = ImageDraw.Draw(d_img)
    d.rectangle([0, int(H * .82), W, H], fill=(150, 156, 168))
    d_img = d_img.filter(ImageFilter.GaussianBlur(10))
    plant = glow(lambda g: [g.ellipse([W * .04 + i * 40, H * .45 - i * 22, W * .04 + 220 + i * 40, H * .85], fill=(60, 120, 80))
                            for i in range(4)], 28, .9)
    out = add(d_img, beams)
    arr = np.asarray(out, np.float32) * 0.9 + plant * 0.5
    save(Image.fromarray(arr.clip(0, 255).astype(np.uint8), "RGB"), "bright-office")


# 5 ─────────────────────────────────────────────── city night bokeh
def city_night():
    base = gradient((10, 14, 34), (22, 12, 40), 0.15)
    save(add(base, bokeh([(255, 200, 90), (90, 170, 255), (255, 90, 140), (140, 255, 220), (255, 255, 255)], 110, 14, 70, 23, 0.7, 2)), "city-night")


# 6 ─────────────────────────────────────────────── soft green plants bokeh
def green_bokeh():
    rng = random.Random(5)
    base = gradient((22, 40, 30), (10, 22, 18), 0.4)
    leaves = Image.new("RGB", (W, H), (0, 0, 0))
    d = ImageDraw.Draw(leaves)
    for _ in range(60):
        x, y, r = rng.randint(0, W), rng.randint(0, H), rng.randint(60, 190)
        g = rng.randint(70, 150)
        d.ellipse([x - r, y - r * .5, x + r, y + r * .5], fill=(20, g, 55))
    leaves = leaves.filter(ImageFilter.GaussianBlur(40))
    lights = bokeh([(190, 255, 170), (255, 240, 160), (140, 230, 150)], 45, 25, 80, 31, .55, 4)
    save(add(base, np.asarray(leaves, np.float32) * .9, lights), "green-garden")


# 7 ─────────────────────────────────────────────── clean concrete / minimal grey
def minimal_wall():
    rng = np.random.default_rng(3)
    base = gradient((92, 96, 104), (54, 58, 66), 0.5)
    tex = rng.normal(0, 9, (H // 4, W // 4)).astype(np.float32)
    tex = np.asarray(Image.fromarray(((tex - tex.min()) / (tex.max() - tex.min()) * 255).astype(np.uint8)).resize((W, H), Image.BICUBIC)
                     .filter(ImageFilter.GaussianBlur(6)), np.float32) - 128
    arr = np.asarray(base, np.float32) + tex[..., None] * .22
    img = Image.fromarray(arr.clip(0, 255).astype(np.uint8), "RGB")
    spot = glow(lambda g: g.ellipse([W * .25, -H * .2, W * .75, H * .55], fill=(255, 255, 255)), 160, .20)
    save(add(img, spot), "concrete-minimal")


# 8 ─────────────────────────────────────────────── sunset gradient glow
def sunset():
    base = gradient((30, 24, 70), (230, 110, 90), 0.0)
    sun = glow(lambda g: g.ellipse([W * .38, H * .62, W * .62, H * 1.05], fill=(255, 190, 120)), 120, 1.0)
    save(add(base, sun, bokeh([(255, 210, 160), (255, 150, 140)], 22, 30, 90, 41, .35, 5)), "sunset-glow")


# 9 ─────────────────────────────────────────────── dark studio, spotlight (for talking-head)
def dark_spotlight():
    base = gradient((16, 17, 22), (6, 6, 9))
    spot = glow(lambda g: g.ellipse([W * .22, -H * .3, W * .78, H * .85], fill=(95, 105, 140)), 150, .55)
    save(add(base, spot), "dark-spotlight")


# ───────────────────────────── studio scenes (depth-of-field look) ─────────────────────────────
def _font(size):
    from PIL import ImageFont
    for f in ("/System/Library/Fonts/Supplemental/Arial Rounded Bold.ttf", "/System/Library/Fonts/Helvetica.ttc",
              "/Library/Fonts/Arial.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"):
        try:
            return ImageFont.truetype(f, size)
        except Exception:
            pass
    return ImageFont.load_default()


def foam_studio():
    """Acoustic-foam wall + boom-arm microphone silhouette + warm lamp."""
    img = gradient((30, 30, 36), (12, 12, 16))
    d = ImageDraw.Draw(img)
    cell = 120
    for r in range(0, H, cell):
        for c in range(0, W, cell):
            shade = 34 + ((r // cell + c // cell) % 2) * 14
            d.polygon([(c, r), (c + cell, r), (c + cell // 2, r + cell)], fill=(shade, shade, shade + 6))
            d.polygon([(c, r + cell), (c + cell, r + cell), (c + cell // 2, r)], fill=(shade - 10, shade - 10, shade - 4))
    img = img.filter(ImageFilter.GaussianBlur(9))
    # boom arm + microphone (blurred silhouette, right side)
    mic = Image.new("RGB", (W, H), (0, 0, 0))
    m = ImageDraw.Draw(mic)
    m.line([(W * .96, H * .02), (W * .80, H * .30), (W * .74, H * .46)], fill=(28, 28, 32), width=22)
    m.rounded_rectangle([W * .715, H * .44, W * .765, H * .62], radius=24, fill=(60, 62, 70))
    m.rounded_rectangle([W * .722, H * .46, W * .758, H * .60], radius=18, fill=(90, 92, 100))
    mic = mic.filter(ImageFilter.GaussianBlur(7))
    lamp = glow(lambda g: g.ellipse([W * .04, H * .05, W * .22, H * .36], fill=(255, 170, 90)), 110, .75)
    out = np.asarray(img, np.float32)
    mm = np.asarray(mic, np.float32)
    out = np.where(mm.sum(-1, keepdims=True) > 8, mm, out)
    save(add(Image.fromarray(out.clip(0, 255).astype(np.uint8), "RGB"), lamp), "studio-foam-mic")


def on_air_neon():
    """Dark brick-ish wall with a glowing red ON AIR sign."""
    rng = random.Random(9)
    img = gradient((26, 18, 20), (12, 9, 10))
    d = ImageDraw.Draw(img)
    bh, bw = 54, 130
    for r, y in enumerate(range(0, H, bh)):
        off = (r % 2) * bw // 2
        for x in range(-bw, W, bw):
            t = rng.randint(-8, 10)
            d.rectangle([x + off, y, x + off + bw - 5, y + bh - 5], fill=(58 + t, 30 + t // 2, 26 + t // 2))
    img = img.filter(ImageFilter.GaussianBlur(11))
    sign = Image.new("RGB", (W, H), (0, 0, 0))
    sd = ImageDraw.Draw(sign)
    x0, y0, x1, y1 = W * .38, H * .08, W * .62, H * .26
    sd.rounded_rectangle([x0, y0, x1, y1], radius=26, outline=(255, 60, 60), width=10)
    f = _font(int((y1 - y0) * .5))
    tw = sd.textlength("ON AIR", font=f)
    sd.text(((x0 + x1 - tw) / 2, y0 + (y1 - y0) * .22), "ON AIR", font=f, fill=(255, 90, 90))
    halo = np.asarray(sign.filter(ImageFilter.GaussianBlur(40)), np.float32) * 2.2
    core = np.asarray(sign.filter(ImageFilter.GaussianBlur(4)), np.float32)
    save(add(img, halo, core), "studio-on-air")


def softbox_studio():
    """Photo/video studio: two softboxes on stands against a dark cyclorama."""
    img = gradient((54, 56, 64), (18, 19, 24))
    boxes = glow(lambda g: (g.rounded_rectangle([W * .06, H * .10, W * .20, H * .62], radius=14, fill=(255, 250, 240)),
                            g.rounded_rectangle([W * .80, H * .10, W * .94, H * .62], radius=14, fill=(255, 250, 240))), 22, .9)
    stands = Image.new("RGB", (W, H), (0, 0, 0))
    sd = ImageDraw.Draw(stands)
    for cx in (W * .13, W * .87):
        sd.line([(cx, H * .62), (cx, H * .98)], fill=(20, 20, 22), width=12)
        sd.line([(cx - 70, H * .98), (cx + 70, H * .98)], fill=(20, 20, 22), width=10)
    stands = np.asarray(stands.filter(ImageFilter.GaussianBlur(8)), np.float32)
    spill = glow(lambda g: [g.ellipse([cx - 420, H * .05, cx + 420, H * .85], fill=(120, 115, 105)) for cx in (W * .13, W * .87)], 160, .5)
    base = add(img, spill)
    arr = np.asarray(base, np.float32)
    arr = np.where(stands.sum(-1, keepdims=True) > 8, stands, arr)
    save(add(Image.fromarray(arr.clip(0, 255).astype(np.uint8), "RGB"), boxes), "studio-softboxes")


def control_room():
    """Mixing/control room: glowing monitors + fader desk, deep blue tones."""
    img = gradient((14, 18, 30), (6, 8, 14))
    d = ImageDraw.Draw(img)
    d.rectangle([0, int(H * .74), W, H], fill=(18, 20, 28))
    for i in range(46):
        x = int(W * .08 + i * (W * .84 / 46))
        h = random.Random(i).randint(18, 60)
        d.rectangle([x, int(H * .80) - h // 2, x + 12, int(H * .80) + h // 2], fill=(70, 80, 100))
        d.rectangle([x - 4, int(H * .80) - 4, x + 16, int(H * .80) + 4], fill=(150, 160, 190))
    img = img.filter(ImageFilter.GaussianBlur(10))
    mons = glow(lambda g: [g.rounded_rectangle([x, H * .14, x + W * .21, H * .50], radius=12, fill=c)
                           for x, c in ((W * .09, (60, 120, 220)), (W * .395, (90, 70, 210)), (W * .70, (50, 170, 200)))], 22, .85)
    ambient = glow(lambda g: g.ellipse([W * .1, H * .0, W * .9, H * .7], fill=(40, 60, 110)), 180, .45)
    save(add(img, ambient, mons), "studio-control-room")


def cyclorama_white():
    """Bright white cyc wall with soft floor falloff, photo-studio look."""
    img = gradient((246, 247, 250), (206, 210, 218))
    d = ImageDraw.Draw(img)
    d.rectangle([0, int(H * .78), W, H], fill=(196, 200, 208))
    img = img.filter(ImageFilter.GaussianBlur(40))
    arm = glow(lambda g: g.line([(W * .94, H * .0), (W * .86, H * .34)], fill=(70, 72, 80), width=10), 8, 1.0)
    arr = np.asarray(img, np.float32) - arm * .35
    save(Image.fromarray(arr.clip(0, 255).astype(np.uint8), "RGB"), "studio-white-cyc")


if __name__ == "__main__":
    for fn in (warm_bokeh, podcast_panels, bookshelf, window_light, city_night, green_bokeh,
               minimal_wall, sunset, dark_spotlight,
               foam_studio, on_air_neon, softbox_studio, control_room, cyclorama_white):
        fn()
