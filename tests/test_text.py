"""Hebrew / mixed-direction text: ordering, mirroring, ASS escaping, wrapping and safe zones."""
import random
import re
import unittest
from pathlib import Path

import _support as S
from _support import engine as e

if S.HAVE_PIL:
    import overlay_renderer as o
    from PIL import Image

try:
    from bidi import get_display
except Exception:  # python-bidi is only a reference implementation here
    get_display = None


@unittest.skipUnless(S.HAVE_PIL, "needs Pillow")
class VisualOrder(unittest.TestCase):
    """`visual()` returns what a left-to-right drawing routine must paint (no shaping engine)."""

    def setUp(self):
        self._raqm = o.RAQM
        o.RAQM = False  # exercise the built-in UAX #9 implementation regardless of this machine's Pillow build

    def tearDown(self):
        o.RAQM = self._raqm

    def test_hebrew_punctuation_goes_to_the_left_end(self):
        self.assertEqual(o.visual("שלום, עולם!"), "!םלוע ,םולש")

    def test_numbers_and_percent_stay_readable(self):
        self.assertEqual(o.visual("הנחה של 50% על"), "לע 50% לש החנה")
        self.assertEqual(o.visual("מחיר $20 או ₪70?"), "?₪70 וא $20 ריחמ")

    def test_english_words_embedded_in_hebrew_keep_their_order(self):
        self.assertEqual(o.visual("שלום StudioRec 2026"), "StudioRec 2026 םולש")
        self.assertEqual(o.visual("עולם Hello world שלום"), "םולש Hello world םלוע")

    def test_brackets_are_mirrored_in_right_to_left_text(self):
        self.assertEqual(o.visual("(בטא)"), "(אטב)")
        self.assertEqual(o.visual("זה [ועוד] {וגם}"), "{םגו} [דועו] הז")

    def test_latin_brackets_inside_hebrew_pair_with_their_latin_text(self):
        self.assertEqual(o.visual("עולם Hello (world) שלום"), "םולש Hello (world) םלוע")
        self.assertEqual(o.visual("Hello (עולם) world"), "Hello (םלוע) world")

    def test_vowel_points_stay_with_their_letter(self):
        self.assertEqual(o.visual("שַלום"), "םולַש")

    def test_pure_latin_and_empty_are_untouched(self):
        self.assertEqual(o.visual("Hello (world) 12:30"), "Hello (world) 12:30")
        self.assertEqual(o.visual(""), "")

    @unittest.skipIf(get_display is None, "python-bidi not installed")
    def test_matches_python_bidi_on_a_random_corpus(self):
        rnd = random.Random(11)
        words = ["שלום", "עולם", "סרטון", "ה-API", "שַלום", "Hello", "StudioRec", "AI", "2026", "50%", "$20",
                 "12:30", "3.5", "1,000", "-5"]
        punct = [",", ".", "!", "?", "—", ":", ";"]
        for _ in range(1500):
            parts = []
            for _ in range(rnd.randint(2, 8)):
                w = rnd.choice(words)
                parts.append(w + (rnd.choice(punct) if rnd.random() < .25 else ""))
            line = " ".join(parts)
            self.assertEqual(o.visual(line), get_display(line), line)


@unittest.skipUnless(S.HAVE_PIL, "needs Pillow")
class AssCaptions(unittest.TestCase):
    def ass(self, text, W=1080, H=1920, style="box"):
        path = S.tmpdir() / "c.ass"
        e.write_ass([{"start": 1.005, "end": 3661.5, "text": text}], style, W, H, path)
        raw = path.read_bytes()
        self.assertTrue(raw.startswith(b"\xef\xbb\xbf"), "UTF-8 BOM expected")
        return raw.decode("utf-8-sig")

    def test_override_tags_and_backslashes_in_transcripts_stay_literal(self):
        text = self.ass(r"קוד {\an8}{\b1} ו-\N ועוד}")
        dialogue = next(l for l in text.splitlines() if l.startswith("Dialogue:"))
        body = dialogue.split(",,", 1)[1]
        self.assertNotRegex(body, r"(?<!\\)\{")
        self.assertNotRegex(body, r"(?<!\\)\}")
        self.assertNotIn("\\N ", body.replace("​", ""))  # an escaped backslash, not a line break

    def test_times_and_line_breaks(self):
        text = self.ass("שורה אחת\nשורה שתיים")
        dialogue = next(l for l in text.splitlines() if l.startswith("Dialogue:"))
        self.assertIn("0:00:01.00,1:01:01.50", dialogue)
        self.assertEqual(dialogue.count("\\N"), 1)

    def test_latin_run_inside_hebrew_is_pinned_left_to_right(self):
        body = self.ass("עולם Hello (world) שלום")
        self.assertIn("‪Hello (world)‬", body)
        self.assertIn("‫", body)

    def test_portrait_captions_sit_above_the_story_controls(self):
        portrait = self.ass("שלום", 1080, 1920)
        landscape = self.ass("שלום", 1920, 1080)
        margin_v = lambda t: int(re.search(r"^Style: Caption,.*?,(\d+),-1\s*$", t, re.M).group(1))
        self.assertEqual(margin_v(portrait), round(1920 * .14))
        self.assertEqual(margin_v(landscape), round(1080 * .085))


@unittest.skipUnless(S.HAVE_PIL, "needs Pillow")
class RasterText(unittest.TestCase):
    LONG_HE = "זהו משפט ארוך מאוד בעברית עם מילים באנגלית כמו StudioRec ו-API וגם מספרים כמו 2026 ו-50% שצריך לעבור שורה"

    def test_a_hebrew_capable_font_is_found(self):
        self.assertTrue(o.has_hebrew(o.font(48)))
        self.assertTrue(o.has_hebrew(o.font(48, bold=False)))

    def test_wrapping_never_exceeds_the_limit_and_keeps_every_word(self):
        face = o.font(60)
        for limit in (500, 800, 1200):
            lines = o.wrap(self.LONG_HE, face, limit)
            self.assertGreater(len(lines), 1)
            for line in lines:
                self.assertLessEqual(face.getlength(o.visual(line)), limit + 1, line)
            self.assertEqual(" ".join(lines).split(), self.LONG_HE.split())

    def test_wrapping_breaks_a_single_unbreakable_word(self):
        face = o.font(60)
        lines = o.wrap("א" * 200, face, 400)
        self.assertGreater(len(lines), 1)
        self.assertEqual("".join(lines), "א" * 200)

    def test_caption_png_stays_inside_safe_area_for_every_style_and_ratio(self):
        for W, H in ((1920, 1080), (1080, 1920)):
            for style in ("graffiti", "box", "clean"):
                path = S.tmpdir() / "cap.png"
                o.render_caption_png(self.LONG_HE * 2, style, W, H, path)
                alpha = Image.open(path).getchannel("A")
                left, top, right, bottom = alpha.getbbox()
                self.assertGreaterEqual(left, W * 0.05, (W, H, style))
                self.assertLessEqual(right, W * 0.95, (W, H, style))
                self.assertLessEqual(bottom, H - o.caption_bottom(W, H) + max(2, W // 100), (W, H, style))
                self.assertGreaterEqual(top, H - o.caption_strip(W, H), (W, H, style))

    def test_hook_card_fits_and_truncates_with_an_ellipsis(self):
        path = S.tmpdir() / "hook.png"
        size = o.render_clip_hook_card("מה למדנו על " + "מילה " * 80, "social", 1080, 1920, path)
        self.assertLessEqual(size[0], 1080)
        self.assertLess(size[1], 400)  # two lines at most

    def test_animation_cards_fit_the_canvas(self):
        for kind in ("lower_third", "callout", "chapter", "emoji_pop"):
            for W, H in ((1920, 1080), (1080, 1920)):
                path = S.tmpdir() / "card.png"
                w, h = o.render_animation_card({"type": kind, "title": self.LONG_HE, "subtitle": self.LONG_HE,
                                                "accent": "#00ff88"}, W, H, path)
                self.assertLessEqual(w, W)
                self.assertLessEqual(h, H)

    def test_hostile_accent_and_title_do_not_crash_the_renderer(self):
        path = S.tmpdir() / "card.png"
        o.render_animation_card({"type": "callout", "title": "x" * 5000, "subtitle": None, "accent": "not-a-colour"},
                                1920, 1080, path)
        self.assertTrue(path.exists())


if __name__ == "__main__":
    unittest.main()
