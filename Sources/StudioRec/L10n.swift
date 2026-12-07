import Foundation

/// שפת הממשק: עברית או אנגלית. נשמר בהגדרות.
enum L {
    static var isEnglish: Bool { UserDefaults.standard.string(forKey: "uiLang") == "en" }
}

/// מחזיר את הטקסט בשפת הממשק הנוכחית.
func tr(_ he: String, _ en: String) -> String { L.isEnglish ? en : he }
