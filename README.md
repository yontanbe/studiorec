# StudioRec

**אולפן הקלטה, עריכת AI אולפנית ויצירת קליפים מקומי — למק, ווינדוס ולינוקס.**  
**Local-first Screen, Camera & Studio Voice Recorder, Premiere-style AI Magic Studio, and 9:16 Clip Generator for macOS, Windows & Linux.**

100% מקומי על המחשב שלך. בלי מפתחות API, בלי ענן חובה — משתמש ישירות בחשבונות ה-AI CLI שכבר מחוברים אצלך (`Claude Code`, `Codex`, `Antigravity`, `Gemini CLI`).

---

## ⚡ התקנה בשורה אחת / One-Line Install

### macOS (Apple Silicon / Intel)
```bash
curl -fsSL https://raw.githubusercontent.com/yontanbe/studiorec/main/install.sh | bash
```
או דאבל-קליק על **`StudioRec-Install.command`** מתוך התיקייה (מתקין גם את האפליקציה הטבעית `StudioRec.app` וגם את `studiorec-web`).

### Windows (PowerShell)
```powershell
irm https://raw.githubusercontent.com/yontanbe/studiorec/main/install.ps1 | iex
```
או דאבל-קליק על **`install-windows.bat`** (יוצר קיצור דרך `StudioRec` על שולחן העבודה).

### Linux (Ubuntu / Debian / Fedora / Arch)
```bash
curl -fsSL https://raw.githubusercontent.com/yontanbe/studiorec/main/install.sh | bash
```
מתקין את מנוע העיבוד, FFmpeg + `libass`, `whisper.cpp`, מודלי השפה ואת **`~/.local/bin/studiorec`** + קיצור בתפריט האפליקציות.

### Electron Desktop Packaging (`desktop/`)
לבניית אפליקציית דסקטופ עצמאית (`.exe` / `.AppImage` / `.dmg`):
```bash
cd desktop && npm install
npm run dist:win     # Windows NSIS installer
npm run dist:linux   # Linux AppImage
npm run dist:mac     # macOS DMG
```

---

## ✨ מה יש בפנים / Features

### 🎙️ הקלטה חיה / Live Recording
- **רקע חי של Apple Vision בזמן ההקלטה / Live Apple Vision Background**: טשטוש, אולפן כהה/חם, גרדיאנט או תמונה מותאמת בזמן אמת (macOS).
- **פאנל HUD צף ובלתי נראה להקלטה / Invisible Floating HUD (`sharingType = .none`)**: שעון, מד מיקרופון חי, השהיה/המשך, כפתור מספריים ("מחק את המשפט האחרון"), סימנייה וטלפרומפטר — לא נכנס לוידאו המוקלט.
- **Cross-Platform Web Studio (`engine/studio_web.py`)**: מקליט מסך + מצלמה + מיקרופון ב-WebRTC עם תצוגת Canvas חיה, מד עוצמה וייבוא קבצי וידאו קיימים (MP4/MOV/WebM).
- **פקודות קוליות תוך כדי הקלטה**: אמור `"קלוד מחק"` / `"מחק את זה"` / `"Claude delete"` כדי לחתוך טייק חוזר אוטומטית.

### ✨ במאי AI בסגנון Premiere Pro / Premiere-style AI Magic Studio
- **עובד בכל אורך סרטון (Any Video Length)**: ניתוח מבוזר (Map-Reduce) על סגמנטים חופפים של התמלול — לסרטוני 30 שניות או הדרכות של שעתיים.
- **ציר זמן רב-ערוצי (Multi-Track Visual Timeline)**: ערוצי וידאו, סאונד, חיתוכי AI (עם נימוק ואפשרות אישור/ביטול), זום ואנימציות, פרקים וקליפים.
- **זום חכם להדרכות / Smart Tutorial Auto-Zoom In/Out**: מזהה איפה יש תנועה/לחיצה במסך ומתמקד אוטומטית באזור הפעיל עם אנימציית זום חלקה.
- **7 תבניות אולפן / 7 Studio Templates**: `Loom Bubble`, `Studio Frame`, `Slides 70/30`, `Studio Podcast`, `Reels 9:16`, `Half & Half`, `Screen Only` + 6 ערכות צבע לבמה.
- **3 קליפים לרשתות + 3 קליפים לסטורי (9:16)**: בוחר אוטומטית 3 רגעי שיא ל-Reels/TikTok/Shorts (25–60 שנ') ו-3 רגעי Story חדים (10–25 שנ') עם כותרת פתיחה (Hook) וציון התאמה.

### 🎧 סאונד אולפני וכתוביות צרובות / Broadcast Audio & Captions
- **Spotify Pedalboard + NoiseReduce + DeepFilterNet + 2-Pass EBU R128 (`-16 LUFS`)**: שרשרת סאונד אולפנית לקול (HPF, שער רעש, EQ כירורגי, דה-אסר, קומפרסור כפול ונירמול שידור).
- **אפקטי סאונד פרוצדורליים (Procedural SFX)**: `whoosh_in`, `whoosh_out`, `pop_callout`, `chapter_chime`, `hook_riser` ב-48kHz סטריאו.
- **תמלול וכתוביות צרובות מקומיות**: `ivrit.ai` (`ggml-ivrit-turbo.bin`) לעברית + Whisper (`ggml-large-v3-turbo.bin`) לאנגלית, בסגנונות `Graffiti`, `Box` ו-`Clean` (RTL מלא).

### 🤖 מרכז 4 חשבונות AI (סגנון T3 Code) / 4 Local AI Accounts
בלי הדבקת מפתחות API באפליקציה — בודק ומשתמש בחשבונות ה-CLI המקומיים שלך:
1. **Claude Code** (`claude auth login`)
2. **Codex** (`codex login`)
3. **Antigravity** (`agy login`)
4. **Gemini CLI** (`gemini`)

---

## 🛠️ הרצה מהטרמינל / CLI Usage

```bash
# Launch Cross-Platform Local Web Studio
~/.studiorec/venv/bin/python3 ~/.studiorec/engine/studio_web.py --open

# Check 4 AI CLI accounts status
~/.studiorec/venv/bin/python3 ~/.studiorec/engine/studio_web.py --ai-status

# Run full AI Director pipeline on a recording folder
E="$HOME/.studiorec/venv/bin/python3 $HOME/.studiorec/engine/studiorec_engine.py"
$E director_all ~/Movies/StudioRec/<session> --provider claude --lang he
```

CI: `tests/smoke.sh` + syntax & compile checks run on every push to `main` / `master` via [`.github/workflows/build.yml`](.github/workflows/build.yml).
