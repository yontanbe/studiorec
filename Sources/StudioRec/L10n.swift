import Foundation
import SwiftUI

/// שפת הממשק: עברית או אנגלית. נשמר בהגדרות (מפתח אחד: "uiLang").
/// מקור האמת היחיד הוא UserDefaults["uiLang"]; כל @AppStorage("uiLang") קורא ממנו.
enum L {
    static let key = "uiLang"

    static var isEnglish: Bool { UserDefaults.standard.string(forKey: key) == "en" }

    /// כיוון הממשק לפי קוד שפה ("en" => LTR, כל השאר => RTL).
    static func direction(for lang: String) -> LayoutDirection {
        lang == "en" ? .leftToRight : .rightToLeft
    }

    static func locale(for lang: String) -> Locale {
        Locale(identifier: lang == "en" ? "en_US" : "he_IL")
    }

    /// עוטף טקסט בבידוד כיווני LTR (LRI..PDI) כדי שנתיבים, שמות קבצים וקודי זמן
    /// לא יסודרו מחדש כשהם מוטבעים בתוך משפט בעברית.
    static func ltr(_ s: String) -> String { "\u{2066}\(s)\u{2069}" }
}

/// מחזיר את הטקסט בשפת הממשק הנוכחית.
func tr(_ he: String, _ en: String) -> String { L.isEnglish ? en : he }

/// מיישם את שפת הממשק על שורש של חלון / פאנל צף: כיוון פריסה + locale,
/// ומתעדכן אוטומטית כשהשפה משתנה (כי הוא עצמו צופה ב-@AppStorage).
struct UILanguage: ViewModifier {
    @AppStorage(L.key) private var uiLang = "he"

    func body(content: Content) -> some View {
        content
            .environment(\.layoutDirection, L.direction(for: uiLang))
            .environment(\.locale, L.locale(for: uiLang))
    }
}

extension View {
    /// להחיל על שורש כל Scene / NSHostingView.
    func uiLanguage() -> some View { modifier(UILanguage()) }

    /// אי טכני שחייב להישאר LTR בכל שפה: ציר זמן, קודי זמן, כפתורי תחבורה, נתיבים.
    func ltrIsland() -> some View { environment(\.layoutDirection, .leftToRight) }
}
