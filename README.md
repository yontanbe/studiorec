# StudioRec

הקלטת מסך, מצגת, מצלמה ומיקרופון על המק, עם ניקוי סאונד לרמת אולפן, תמלול בעברית ובאנגלית וכתוביות צרובות. הכל מקומי.

## התקנה

```
git clone <כתובת הריפו> StudioRec
cd StudioRec
./install.sh
```

דרישות: macOS 15 ומעלה, Apple Silicon, Homebrew.

## שימוש

1. אייקון StudioRec בשורת התפריטים, התחל הקלטה, עצור.
2. ההקלטה נשמרת ב ~/Movies/StudioRec/<תאריך>/ עם screen.mov, camera.mov, mic.wav.
3. עבד את ההקלטה האחרונה מהתפריט, או מהטרמינל:

```
~/.studiorec/venv/bin/python3 ~/.studiorec/engine/studiorec_engine.py all <תיקיית הקלטה> --layout loom --lang he
```

פריסות: loom, podcast, split. התוצאה: final.mp4 בתיקיית ההקלטה.

פרטים ותוכנית: docs/PLAN.md
