# StudioRec

הקלטת מסך, מצגת, מצלמה ומיקרופון על המק, בסגנון ריברסייד ולום. סאונד פודקאסט של אולפן, תמלול בעברית ובאנגלית, כתוביות צרובות ועריכה עם Claude Code. הכל רץ מקומית.

## Guides and website

- Website and demo: https://yontanbe.github.io/studiorec/
- Full guide in English: https://jonathanai.io/blog/studiorec-mac-screen-recorder
- מדריך מלא בעברית: https://theailazyleader.com/he/blog/studiorec-mac-screen-recorder-guide-hebrew
- More free tools: https://github.com/yontanbe/free-tools

## התקנה

```
git clone https://github.com/yontanbe/studiorec.git
cd studiorec
./install.sh
```

דרישות: macOS 15 ומעלה, Apple Silicon, Homebrew. בשביל עריכה עם Claude צריך Claude Code מותקן ומחובר (`claude` בטרמינל).

## מה יש

הקלטה
- מסך, מצלמה ומיקרופון במקביל, כל אחד בקובץ נפרד (מסך HEVC עד 60 פריימים, מיקרופון WAV 24 ביט)
- מד מיקרופון חי לפני ובזמן הקלטה, וקיצור ל Voice Isolation של אפל
- השהיה והמשך, ספירה לאחור, Shift Cmd R
- פאנל צף ליד המצלמה שלא נכנס להקלטה: זמן, מד מיקרופון, השהיה, עצירה, מספריים (מחק את המשפט האחרון), סימנייה, טלפרומפטר עם מהירות וגודל טקסט
- בועת מצלמה צפה

עריכה
- תבניות: עיגול (גוררים ומשנים גודל), חצי חצי, מפוצל 9:16, פודקאסט, רק מסך
- לוגו PNG שקוף בכל פינה, עם גודל ושקיפות
- החלפת רקע מאחוריך: טשטוש או תמונה (Vision של אפל, מקומי)
- חיתוך אוטומטי של השקט בהתחלה ובסוף
- תמלול שאפשר לערוך, מספריים לכל קטע, ציר זמן עם חיתוכים וסימניות
- פקודה קולית בזמן הקלטה: קלוד מחק, מחק את זה, Claude delete
- עריכה עם Claude Code: הוראה חופשית בטקסט, או ניקוי אוטומטי של טייקים חוזרים, גמגומים ומילוי
- סאונד אולפן: DeepFilterNet, EQ לקול, שער רעש, דה אסר, קומפרסור, נירמול ל 16 LUFS
- כתוביות צרובות: גרפיטי, קופסה, נקי
- ממשק בעברית ובאנגלית

## מהטרמינל

```
E=~/.studiorec/venv/bin/python3 ~/.studiorec/engine/studiorec_engine.py
$E all <תיקיית הקלטה>
$E claude <תיקיית הקלטה> --instruction "תמחק את החלק על המחיר"
$E claude <תיקיית הקלטה> --auto
```

בדיקות: `tests/smoke.sh` רץ על כל שינוי על מק בענן (GitHub Actions), והאפליקציה הבנויה מתפרסמת ב Releases.
