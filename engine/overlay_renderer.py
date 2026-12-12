"""Raster assets for StudioRec. Text stays in logical order until each line is drawn."""
import math
import re
import unicodedata
from functools import lru_cache
from pathlib import Path

from PIL import Image, ImageColor, ImageDraw, ImageFilter, ImageFont, features

try:
    from bidi import get_display
except ImportError:
    try:
        from bidi.algorithm import get_display
    except ImportError:
        get_display = None

try:
    from arabic_reshaper import reshape
except ImportError:
    reshape = None

RAQM = features.check_feature("raqm")
LANCZOS = Image.Resampling.LANCZOS


@lru_cache(maxsize=64)
def font(size, bold=True):
    face = "Arial Bold.ttf" if bold else "Arial.ttf"
    candidates = [
        # macOS
        f"/System/Library/Fonts/Supplemental/{face}",
        "/System/Library/Fonts/SFHebrew.ttf",
        "/Library/Fonts/Arial Unicode.ttf",
        "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
        # Windows
        *(
            (
                "C:/Windows/Fonts/arialbd.ttf",
                "C:/Windows/Fonts/segoeuib.ttf",
                "C:/Windows/Fonts/arial.ttf",
                "C:/Windows/Fonts/segoeui.ttf",
            )
            if bold
            else (
                "C:/Windows/Fonts/arial.ttf",
                "C:/Windows/Fonts/segoeui.ttf",
                "C:/Windows/Fonts/arialbd.ttf",
                "C:/Windows/Fonts/segoeuib.ttf",
            )
        ),
        # Linux
        *(
            (
                "/usr/share/fonts/truetype/noto/NotoSansHebrew-Bold.ttf",
                "/usr/share/fonts/truetype/noto/NotoSansBold.ttf",
                "/usr/share/fonts/truetype/noto/NotoSans-Bold.ttf",
                "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
                "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans-Bold.ttf",
            )
            if bold
            else (
                "/usr/share/fonts/truetype/noto/NotoSansHebrew-Regular.ttf",
                "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
                "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
                "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf",
                "/usr/share/fonts/truetype/noto/NotoSansHebrew-Bold.ttf",
                "/usr/share/fonts/truetype/noto/NotoSansBold.ttf",
                "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
            )
        ),
        "DejaVuSans-Bold.ttf" if bold else "DejaVuSans.ttf",
        "DejaVuSans.ttf",
        "Arial.ttf",
    ]
    for path in candidates:
        try:
            return ImageFont.truetype(path, max(1, int(size)))
        except OSError:
            continue
    raise RuntimeError("Install a Hebrew-capable Arial or DejaVu Sans font.")


def rtl(line):
    for ch in line:
        direction = unicodedata.bidirectional(ch)
        if direction in ("R", "AL", "L"):
            return direction != "L"
    return False


def visual(line):
    if RAQM:
        return line  # FreeType/RAQM shapes logical text and resolves BiDi itself.
    if reshape and re.search(r"[\u0600-\u06ff]", line):
        line = reshape(line)
    if get_display:
        return get_display(line)
    # Resolve neutral groups between like-direction neighbours. Keep English phrases,
    # numbers and combining marks intact when reversing runs on a basic FreeType build.
    base = "R" if rtl(line) else "L"
    groups = []
    for ch in line:
        if groups and unicodedata.combining(ch):
            groups[-1] += ch
        else:
            groups.append(ch)
    directions = []
    for group in groups:
        direction = unicodedata.bidirectional(group[0])
        directions.append("R" if direction in ("R", "AL") else "L" if direction in ("L","EN","AN") else None)
    previous = base
    i = 0
    while i < len(groups):
        if directions[i]:
            previous = directions[i]
            i += 1
            continue
        end = i + 1
        while end < len(groups) and not directions[end]:
            end += 1
        following = directions[end] if end < len(groups) else base
        directions[i:end] = [previous if previous == following else base] * (end - i)
        i = end
    runs = []
    i = 0
    mirror = str.maketrans("()[]{}<>", ")(][}{><")
    while i < len(groups):
        end = i + 1
        while end < len(groups) and directions[end] == directions[i]:
            end += 1
        run = groups[i:end]
        runs.append("".join(reversed(run)).translate(mirror) if directions[i] == "R" else "".join(run))
        i = end
    return "".join(reversed(runs) if base == "R" else runs)


def wrap(text, face, limit):
    lines = []
    for paragraph in str(text or "").splitlines():
        line = ""
        for word in paragraph.split():
            candidate = f"{line} {word}".strip()
            if face.getlength(visual(candidate)) <= limit:
                line = candidate
                continue
            if line:
                lines.append(line)
            line = ""
            for ch in word:
                if line and face.getlength(visual(line + ch)) > limit:
                    lines.append(line)
                    line = ""
                line += ch
        if line:
            lines.append(line)
    return lines


def badge_font(text, size):
    symbols = "/System/Library/Fonts/Supplemental/Arial Unicode.ttf"
    emoji = "/System/Library/Fonts/Apple Color Emoji.ttc"
    # Apple Color Emoji is a bitmap font with discrete strike sizes.
    if any(ord(ch) >= 0x1F000 or ch == "\ufe0f" for ch in text):
        try:
            strike = min((20, 32, 40, 48, 64, 96, 160), key=lambda n: abs(n - size))
            return ImageFont.truetype(emoji, strike)
        except OSError:
            pass
    try:
        return ImageFont.truetype(symbols, size)
    except OSError:
        return font(size)


def render_animation_card(anim: dict, width: int, height: int, out_path: Path) -> tuple[int, int]:
    kind = anim["type"]
    unit = min(width, height) / 1080
    px = lambda n: max(1, round(n * unit))
    badge = kind == "emoji_pop"
    chapter = kind == "chapter"
    title_font = font(px(58 if chapter or badge else 45))
    if badge and not any(ch.isalnum() for ch in anim.get("title", "")):
        title_font = badge_font(anim.get("title", ""), px(58))
    sub_font = font(px(29), False)
    pad, margin = px(32), px(18)
    max_width = int(width * (0.88 if chapter else 0.68))
    inset = px(24) if kind == "callout" else 0
    available = max(1, max_width - 2 * (pad + margin) - inset)
    title = wrap(anim.get("title"), title_font, available)
    subtitle = wrap(anim.get("subtitle"), sub_font, available)
    rows = [(line, title_font, (252, 253, 255), px(64 if chapter or badge else 52)) for line in title]
    rows += [(line, sub_font, (208, 219, 231), px(39)) for line in subtitle]
    content_w = max((math.ceil(face.getlength(visual(line))) for line, face, _, _ in rows), default=px(40))
    card_w = max(px(400) if chapter else 0, content_w + 2 * pad + inset)
    card_h = 2 * pad + sum(row[3] for row in rows)
    w, h = card_w + 2 * margin, card_h + 2 * margin
    radius = card_h // 2 if badge or chapter else px(20)
    try:
        accent = ImageColor.getrgb(anim.get("accent") or "#FF3B30")[:3]
    except (ValueError, TypeError):
        accent = (255, 59, 48)
    shadow = Image.new("RGBA", (w, h))
    bounds = (margin, margin, w - margin - 1, h - margin - 1)
    ImageDraw.Draw(shadow).rounded_rectangle(bounds, radius, (*accent, 130) if badge else (0, 0, 0, 165))
    shadow = shadow.filter(ImageFilter.GaussianBlur(px(10)))
    card = Image.new("RGBA", (w, h))
    draw = ImageDraw.Draw(card)
    draw.rounded_rectangle(bounds, radius, (18, 24, 38, 240),
                           (*accent, 245) if kind in ("callout", "emoji_pop") else (161, 179, 202, 145), px(2))
    right = rtl(anim.get("title") or anim.get("subtitle") or "")
    left, end = margin + pad, w - margin - pad
    if kind == "lower_third":
        x = w - margin - px(13) if right else margin + px(7)
        draw.rounded_rectangle((x, margin + px(18), x + px(5), h - margin - px(18)), px(2), accent)
    if kind == "callout":
        x = end - px(14) if right else left
        draw.ellipse((x, margin + pad + px(15), x + px(13), margin + pad + px(28)), accent)
        if right:
            end -= inset
        else:
            left += inset
    y = margin + pad
    for line, face, color, advance in rows:
        center = chapter or badge
        x = w // 2 if center else (end if right else left)
        draw.text((x, y), visual(line), font=face, fill=color,
                  anchor="mt" if center else ("rt" if right else "lt"), embedded_color=badge)
        y += advance
    image = Image.alpha_composite(shadow, card)
    image.thumbnail((width, height), LANCZOS)
    image.save(out_path)
    return image.size


def render_clip_hook_card(hook: str, kind: str, width: int, height: int, out_path: Path) -> tuple[int, int]:
    """Draw a translucent headline with room for the platform's side controls."""
    unit = min(width, height) / 1080
    px = lambda n: max(1, round(n * unit))
    w = round(width * .88)
    margin, pad = px(16), px(34)
    available = w - 2 * (margin + pad)
    headline = " ".join(hook.split())
    for size in range(60, 35, -4):
        face = font(px(size))
        lines = wrap(headline, face, available)
        if len(lines) <= 2:
            break
    if len(lines) > 2:
        last = lines[1].rstrip()
        while last and face.getlength(visual(last + "…")) > available:
            last = last[:-1].rstrip()
        lines = [lines[0], last + "…"]
    advance = px(size * 1.22)
    h = 2 * (margin + pad) + advance * len(lines)
    bounds = (margin, margin, w - margin - 1, h - margin - 1)
    shadow = Image.new("RGBA", (w, h))
    ImageDraw.Draw(shadow).rounded_rectangle(bounds, px(30), (0, 0, 0, 175))
    shadow = shadow.filter(ImageFilter.GaussianBlur(px(9)))
    card = Image.new("RGBA", (w, h))
    draw = ImageDraw.Draw(card)
    accent = (255, 83, 168) if kind == "story" else (255, 174, 57)
    draw.rounded_rectangle(bounds, px(30), (16, 20, 32, 221), (*accent, 170), px(2))
    draw.rounded_rectangle((w // 2 - px(55), margin + px(10), w // 2 + px(55), margin + px(16)),
                           px(3), accent)
    for i, line in enumerate(lines):
        draw.text((w // 2, margin + pad + i * advance), visual(line), font=face,
                  fill=(255, 253, 250), anchor="mt")
    image = Image.alpha_composite(shadow, card)
    image.save(out_path)
    return image.size


THEMES = {
    "midnight": ("#101223", "#29203f", "#455083"),
    "obsidian": ("#101114", "#26262e", "#494852"),
    "ocean": ("#082038", "#13516a", "#368c9e"),
    "sunset": ("#37152b", "#812e33", "#c67752"),
    "emerald": ("#092b26", "#164d3e", "#43947b"),
    "minimal": ("#c6cfdc", "#dbe0eb", "#fafbff"),
}


def render_stage_background(theme: str, width: int, height: int, out_path: Path):
    base, edge, light = map(ImageColor.getrgb, THEMES.get(theme, THEMES["midnight"]))
    sw, sh = 320, max(2, round(320 * height / width))
    image = Image.new("RGB", (sw, sh))
    pixels = []
    for j in range(sh):
        y = j / (sh - 1)
        for i in range(sw):
            x = i / (sw - 1)
            diagonal = 0.55 * x + 0.45 * y
            glow = 0.66 * math.exp(-4 * ((x - 0.72) ** 2 + (y + 0.04) ** 2))
            pixels.append(tuple(round((a + (b - a) * diagonal) * (1 - glow) + c * glow)
                                for a, b, c in zip(base, edge, light)))
    image.putdata(pixels)
    image.resize((width, height), Image.Resampling.BICUBIC).save(out_path)


def render_rounded_mask(w: int, h: int, radius: int, out_path: Path):
    mask = Image.new("L", (w * 3, h * 3))
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, 3 * w - 1, 3 * h - 1), radius * 3, 255)
    mask.resize((w, h), LANCZOS).save(out_path)


def render_circle_mask(d: int, border: int, out_path_mask: Path, out_path_ring: Path):
    render_rounded_mask(d, d, d // 2, out_path_mask)
    size = (d + border * 2) * 3
    ring = Image.new("RGBA", (size, size))
    ImageDraw.Draw(ring).ellipse((0, 0, size - 1, size - 1), outline=(250, 252, 255, 245),
                                 width=max(1, 3 * border + 2))
    ring.resize((size // 3, size // 3), LANCZOS).save(out_path_ring)


def render_caption_png(text: str, style: str, width: int, height: int, out_path: Path):
    image = Image.new("RGBA", (width, height))
    draw = ImageDraw.Draw(image)
    size = max(12, round(min(width, height) * 0.053))
    face = font(size)
    lines = wrap(text, face, width * 0.84)
    advance = round(size * 1.35)
    while size > 10 and advance * len(lines) > height * 0.39:
        size = max(10, int(size * .85))
        face = font(size)
        lines = wrap(text, face, width * 0.84)
        advance = round(size * 1.35)
    y = height - round(height * 0.085) - advance * len(lines)
    for line in lines:
        display = visual(line)
        xy = (width // 2, y)
        if style in ("box", "graffiti"):
            l, t, r, b = draw.textbbox(xy, display, font=face, anchor="mt")
            pad = max(2, size // 6)
            draw.rounded_rectangle((l-pad, t-pad, r+pad, b+pad), pad,
                                   (255, 228, 46, 255) if style == "graffiti" else (12, 14, 21, 212))
        draw.text(xy, display, font=face, anchor="mt", fill="black" if style == "graffiti" else "white",
                  stroke_width=max(1, size // 18) if style == "clean" else 0, stroke_fill="black")
        y += advance
    image.save(out_path)
