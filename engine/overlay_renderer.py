"""Raster assets for StudioRec. Text stays in logical order until each line is drawn."""
import math
import re
import unicodedata
from functools import lru_cache
from pathlib import Path

from PIL import Image, ImageColor, ImageDraw, ImageFilter, ImageFont, features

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
    fallback = None
    for path in candidates:
        try:
            face = ImageFont.truetype(path, max(1, int(size)))
        except OSError:
            continue
        # NotoSans-Bold and friends load fine but draw Hebrew as empty boxes; keep looking.
        if has_hebrew(face):
            return face
        fallback = fallback or face
    if fallback is not None:
        return fallback
    raise RuntimeError("Install a Hebrew-capable Arial or DejaVu Sans font.")


def has_hebrew(face) -> bool:
    try:
        return face.getmask("\u05d0").tobytes() != face.getmask("\U0010fffe").tobytes()
    except Exception:
        return True


# Set while rendering a vertical split clip: captions sit just above the seam between the slide (top)
# and the camera (bottom), so they never cover the speaker's face.
CAPTION_ABOVE_SEAM = False


def caption_bottom(width, height):
    """Distance from the bottom edge to the lowest caption line.

    Portrait video keeps captions above the reel/story controls (about the bottom 14%).
    """
    if CAPTION_ABOVE_SEAM and height > width:
        return round(height * 0.52)
    return round(height * (0.14 if height > width else 0.085))


def rtl(line):
    for ch in line:
        direction = unicodedata.bidirectional(ch)
        if direction in ("R", "AL", "L"):
            return direction != "L"
    return False


def reads_rtl(line):
    """Whether a caption reads right to left. Judged by its words, not by the first letter: a Hebrew sentence that
    opens with a product name ("Tailscale נותן...") is still a Hebrew sentence."""
    right = left = 0
    for word in line.split():
        first = next((d for d in map(unicodedata.bidirectional, word) if d in ("R", "AL", "L")), None)
        right += first in ("R", "AL")
        left += first == "L"
    return right > 0 and right * 2 >= left


_BRACKETS = {"(": ")", "[": "]", "{": "}"}
_CLOSERS = {v: k for k, v in _BRACKETS.items()}
_MIRROR = str.maketrans("()[]{}<>\u00ab\u00bb", ")(][}{><\u00bb\u00ab")


def bidi_levels(line, base=None):
    """Unicode Bidirectional Algorithm (UAX #9) for a single line without explicit embeddings.

    Returns (levels, classes): the resolved embedding level of every character.
    """
    chars = list(line)
    n = len(chars)
    cls = [unicodedata.bidirectional(c) for c in chars]
    if base is None:
        base = 1 if rtl(line) else 0
    sos = "R" if base else "L"
    strong = ("L", "R", "AL")
    # W1: a combining mark takes the class of the character before it.
    prev = sos
    for i in range(n):
        if cls[i] == "NSM":
            cls[i] = prev
        elif cls[i] in ("BN", "LRE", "RLE", "LRO", "RLO", "PDF", "LRI", "RLI", "FSI", "PDI"):
            cls[i] = "ON"
        prev = cls[i]
    # W2: European digits after Arabic letters become Arabic digits.
    last = sos
    for i in range(n):
        if cls[i] in strong:
            last = cls[i]
        elif cls[i] == "EN" and last == "AL":
            cls[i] = "AN"
    # W3
    cls = ["R" if c == "AL" else c for c in cls]
    # W4: a lone separator between two numbers of the same kind joins them.
    for i in range(1, n - 1):
        if cls[i] == "ES" and cls[i - 1] == cls[i + 1] == "EN":
            cls[i] = "EN"
        elif cls[i] == "CS" and cls[i - 1] == cls[i + 1] and cls[i - 1] in ("EN", "AN"):
            cls[i] = cls[i - 1]
    # W5: terminators next to European digits become digits.
    i = 0
    while i < n:
        if cls[i] == "ET":
            j = i
            while j < n and cls[j] == "ET":
                j += 1
            if (i > 0 and cls[i - 1] == "EN") or (j < n and cls[j] == "EN"):
                cls[i:j] = ["EN"] * (j - i)
            i = j
        else:
            i += 1
    # W6, W7
    cls = ["ON" if c in ("ES", "ET", "CS") else c for c in cls]
    last = sos
    for i in range(n):
        if cls[i] in ("L", "R"):
            last = cls[i]
        elif cls[i] == "EN" and last == "L":
            cls[i] = "L"
    # N0: paired brackets follow the text they enclose.
    embedding = "R" if base else "L"
    stack, pairs = [], []
    for i, ch in enumerate(chars):
        if cls[i] != "ON":
            continue
        if ch in _BRACKETS:
            stack.append((_BRACKETS[ch], i))
        elif ch in _CLOSERS:
            for depth in range(len(stack) - 1, -1, -1):
                if stack[depth][0] == ch:
                    pairs.append((stack[depth][1], i))
                    del stack[depth:]
                    break
    def direction(c):
        return "R" if c in ("R", "EN", "AN") else "L" if c == "L" else None
    for open_i, close_i in sorted(pairs):
        inside = {direction(c) for c in cls[open_i + 1:close_i]} - {None}
        if not inside:
            continue
        if embedding in inside:
            resolved = embedding
        else:
            opposite = next(iter(inside))
            before = embedding
            for c in reversed(cls[:open_i]):
                if direction(c):
                    before = direction(c)
                    break
            resolved = opposite if before == opposite else embedding
        cls[open_i] = cls[close_i] = resolved
    # N1/N2: neutrals between like directions take that direction, otherwise the paragraph's.
    neutral = ("B", "S", "WS", "ON")
    i = 0
    while i < n:
        if cls[i] in neutral:
            j = i
            while j < n and cls[j] in neutral:
                j += 1
            left = direction(cls[i - 1]) if i > 0 else embedding
            right = direction(cls[j]) if j < n else embedding
            cls[i:j] = [left if left == right else embedding] * (j - i)
            i = j
        else:
            i += 1
    # I1/I2
    levels = []
    for c in cls:
        if base:
            levels.append(base + 1 if c in ("L", "EN", "AN") else base)
        else:
            levels.append(base + 1 if c == "R" else base + 2 if c in ("EN", "AN") else base)
    # L1: trailing whitespace belongs to the paragraph level.
    original = [unicodedata.bidirectional(c) for c in chars]
    for i in range(n - 1, -1, -1):
        if original[i] in ("WS", "S", "B"):
            levels[i] = base
        else:
            break
    return levels, cls


def ass_embed(line):
    """Wrap a logical line in explicit direction controls for libass.

    libass/fribidi builds without UBA 6.3 bracket pairing misplace `(word)` inside Hebrew text,
    so left-to-right runs are fixed explicitly using the levels resolved above.
    """
    if not reads_rtl(line):
        return "\u202a" + line + "\u202c"
    levels, _ = bidi_levels(line, base=1)
    out, i, n = [], 0, len(line)
    while i < n:
        if levels[i] >= 2:
            j = i
            while j < n and levels[j] >= 2:
                j += 1
            out.append("\u202a" + line[i:j] + "\u202c")
            i = j
        else:
            out.append(line[i])
            i += 1
    return "\u202b" + "".join(out) + "\u202c"


def visual(line):
    if RAQM:
        return line  # FreeType/RAQM shapes logical text and resolves BiDi itself.
    if reshape and re.search(r"[\u0600-\u06ff]", line):
        line = reshape(line)
    if not any(unicodedata.bidirectional(c) in ("R", "AL", "AN") for c in line):
        return line
    levels, _ = bidi_levels(line)
    chars = list(line)
    order = list(range(len(chars)))
    top, bottom = max(levels), min((v for v in levels if v % 2), default=None)
    if bottom is not None:
        for level in range(top, bottom - 1, -1):  # L2
            i = 0
            while i < len(order):
                if levels[order[i]] >= level:
                    j = i
                    while j < len(order) and levels[order[j]] >= level:
                        j += 1
                    order[i:j] = reversed(order[i:j])
                    i = j
                else:
                    i += 1
    return "".join(chars[k].translate(_MIRROR) if levels[k] % 2 else chars[k] for k in order)  # L4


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


def caption_strip(width, height):
    """Height of the bottom band of the frame that a caption image needs to cover."""
    if CAPTION_ABOVE_SEAM and height > width:
        return round(height * 0.8)
    return max(2, round(height * (0.6 if height > width else 0.5)))


def render_caption_png(text: str, style: str, width: int, height: int, out_path: Path):
    image = Image.new("RGBA", (width, height))
    draw = ImageDraw.Draw(image)
    size = max(12, round(min(width, height) * 0.053))
    face = font(size)
    lines = wrap(text, face, width * 0.84)
    advance = round(size * 1.35)
    while size > 10 and advance * len(lines) > height * 0.39:  # stays within caption_strip()
        size = max(10, int(size * .85))
        face = font(size)
        lines = wrap(text, face, width * 0.84)
        advance = round(size * 1.35)
    y = height - caption_bottom(width, height) - advance * len(lines)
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
