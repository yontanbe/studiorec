import Foundation
import SwiftUI

// MARK: - Devices & Capture Targets

struct DeviceOption: Identifiable, Hashable {
    let id: String
    let name: String
}

// MARK: - Live Background Settings

enum BackgroundMode: String, Codable, CaseIterable, Identifiable {
    case none
    case blur
    case studioDark
    case studioWarm
    case gradient
    case image

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return tr("רגיל", "Original")
        case .blur: return tr("טשטוש", "Blur")
        case .studioDark: return tr("אולפן כהה", "Dark Studio")
        case .studioWarm: return tr("אולפן חם", "Warm Studio")
        case .gradient: return tr("גרדיאנט", "Gradient")
        case .image: return tr("תמונה", "Image")
        }
    }

    var icon: String {
        switch self {
        case .none: return "person.crop.square"
        case .blur: return "aqi.medium"
        case .studioDark: return "moon.stars.fill"
        case .studioWarm: return "sun.max.fill"
        case .gradient: return "paintpalette.fill"
        case .image: return "photo.fill"
        }
    }
}

enum BackgroundEdge: String, Codable, CaseIterable, Identifiable {
    case tight, normal, soft
    var id: String { rawValue }
    var label: String {
        switch self {
        case .tight: return tr("צמוד", "Tight")
        case .normal: return tr("רגיל", "Normal")
        case .soft: return tr("רך", "Soft")
        }
    }
}

struct BackgroundConfig: Codable, Equatable, Hashable {
    var mode: BackgroundMode = .none
    var blurStrength: Double = 0.85      // 0.15 ... 1.0
    var gradientPreset: String = "ocean" // midnight, ocean, sunset, emerald, purple
    var imagePath: String? = nil
    /// How tightly the person cut-out hugs the body. Tight keeps only the person sharp.
    var edge: BackgroundEdge = .tight

    init(mode: BackgroundMode = .none, blurStrength: Double = 0.85, gradientPreset: String = "ocean",
         imagePath: String? = nil, edge: BackgroundEdge = .tight) {
        self.mode = mode
        self.blurStrength = blurStrength
        self.gradientPreset = gradientPreset
        self.imagePath = imagePath
        self.edge = edge
    }

    enum CodingKeys: String, CodingKey { case mode, blurStrength, gradientPreset, imagePath, edge }

    private static let lastKey = "lastLiveBackground"

    /// The live camera background chosen last time the app was used (blur, gradient, image...).
    static func loadLast() -> BackgroundConfig {
        guard let data = UserDefaults.standard.data(forKey: lastKey),
              var cfg = try? JSONDecoder().decode(BackgroundConfig.self, from: data) else { return BackgroundConfig() }
        if let path = cfg.imagePath, !FileManager.default.fileExists(atPath: path) {
            cfg.imagePath = nil
            if cfg.mode == .image { cfg.mode = .none }
        }
        return cfg
    }

    func saveAsLast() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.lastKey) }
    }

    /// Lenient: missing or unknown values fall back to defaults instead of failing the whole decode.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? c.decode(BackgroundMode.self, forKey: .mode)) ?? .none
        blurStrength = (try? c.decode(Double.self, forKey: .blurStrength)) ?? 0.85
        gradientPreset = (try? c.decode(String.self, forKey: .gradientPreset)) ?? "ocean"
        imagePath = try? c.decodeIfPresent(String.self, forKey: .imagePath)
        edge = (try? c.decode(BackgroundEdge.self, forKey: .edge)) ?? .tight
    }

    var key: String {
        "\(mode.rawValue)|\(String(format: "%.2f", blurStrength))|\(gradientPreset)|\(imagePath ?? "")|\(edge.rawValue)"
    }
}

// MARK: - Stage Themes & Templates

enum StageTheme: String, Codable, CaseIterable, Identifiable {
    case midnight
    case obsidian
    case ocean
    case sunset
    case emerald
    case minimal

    var id: String { rawValue }

    var label: String {
        switch self {
        case .midnight: return tr("חצות", "Midnight")
        case .obsidian: return tr("שחור אולפן", "Obsidian")
        case .ocean: return tr("אוקיינוס", "Ocean")
        case .sunset: return tr("שקיעה", "Sunset")
        case .emerald: return tr("אזמרגד", "Emerald")
        case .minimal: return tr("בהיר נקי", "Minimal")
        }
    }

    var colors: [Color] {
        switch self {
        case .midnight: return [Color(red: 0.06, green: 0.07, blue: 0.14), Color(red: 0.13, green: 0.09, blue: 0.22)]
        case .obsidian: return [Color(red: 0.05, green: 0.05, blue: 0.07), Color(red: 0.09, green: 0.09, blue: 0.12)]
        case .ocean: return [Color(red: 0.04, green: 0.15, blue: 0.28), Color(red: 0.07, green: 0.34, blue: 0.44)]
        case .sunset: return [Color(red: 0.24, green: 0.07, blue: 0.18), Color(red: 0.48, green: 0.17, blue: 0.14)]
        case .emerald: return [Color(red: 0.04, green: 0.18, blue: 0.16), Color(red: 0.08, green: 0.32, blue: 0.24)]
        case .minimal: return [Color(red: 0.88, green: 0.90, blue: 0.94), Color(red: 0.78, green: 0.82, blue: 0.88)]
        }
    }
}

struct TemplatePreset: Identifiable, Codable, Equatable, Hashable {
    var id: String
    var nameHe: String
    var nameEn: String
    var icon: String
    var layout: String           // loom, studio, present, side, split, podcast, screen
    var stageTheme: String       // StageTheme.rawValue
    var camShape: String         // circle, rounded
    var camX: Double
    var camY: Double
    var camSize: Double
    var screenPadding: Double
    var screenRadius: Double
    var captionStyle: String
    var isBuiltIn: Bool = true

    var displayName: String { tr(nameHe, nameEn) }

    static let builtIn: [TemplatePreset] = [
        TemplatePreset(
            id: "preset-loom", nameHe: "מצגת בועה", nameEn: "Loom Bubble", icon: "circle.circle",
            layout: "loom", stageTheme: "midnight", camShape: "circle",
            camX: 0.86, camY: 0.78, camSize: 0.25, screenPadding: 0.0, screenRadius: 0, captionStyle: "graffiti"
        ),
        TemplatePreset(
            id: "preset-studio", nameHe: "מסגרת אולפן", nameEn: "Studio Frame", icon: "macwindow.on.rectangle",
            layout: "studio", stageTheme: "ocean", camShape: "rounded",
            camX: 0.86, camY: 0.78, camSize: 0.26, screenPadding: 0.05, screenRadius: 22, captionStyle: "box"
        ),
        TemplatePreset(
            id: "preset-present", nameHe: "מצגת 70/30", nameEn: "Slides 70/30", icon: "rectangle.split.2x1.fill",
            layout: "present", stageTheme: "midnight", camShape: "rounded",
            camX: 0.85, camY: 0.5, camSize: 0.28, screenPadding: 0.04, screenRadius: 18, captionStyle: "clean"
        ),
        TemplatePreset(
            id: "preset-podcast", nameHe: "פודקאסט אולפני", nameEn: "Studio Podcast", icon: "person.crop.rectangle",
            layout: "podcast", stageTheme: "obsidian", camShape: "rounded",
            camX: 0.5, camY: 0.5, camSize: 0.26, screenPadding: 0.0, screenRadius: 0, captionStyle: "clean"
        ),
        TemplatePreset(
            id: "preset-reels", nameHe: "רילס 9:16", nameEn: "Reels 9:16", icon: "rectangle.split.1x2",
            layout: "split", stageTheme: "sunset", camShape: "rounded",
            camX: 0.5, camY: 0.75, camSize: 0.26, screenPadding: 0.0, screenRadius: 0, captionStyle: "graffiti"
        ),
        TemplatePreset(
            id: "preset-side", nameHe: "חצי חצי", nameEn: "Half & Half", icon: "rectangle.split.2x1",
            layout: "side", stageTheme: "emerald", camShape: "rounded",
            camX: 0.75, camY: 0.5, camSize: 0.26, screenPadding: 0.03, screenRadius: 16, captionStyle: "box"
        ),
        TemplatePreset(
            id: "preset-screen", nameHe: "רק מסך", nameEn: "Screen Only", icon: "display",
            layout: "screen", stageTheme: "obsidian", camShape: "circle",
            camX: 0.86, camY: 0.78, camSize: 0.24, screenPadding: 0.0, screenRadius: 0, captionStyle: "clean"
        )
    ]

    static func loadCustom() -> [TemplatePreset] {
        guard let data = UserDefaults.standard.data(forKey: "customTemplatePresets"),
              let list = try? JSONDecoder().decode([TemplatePreset].self, from: data) else { return [] }
        return list
    }

    static func saveCustom(_ list: [TemplatePreset]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: "customTemplatePresets")
        }
    }
}

// MARK: - AI Providers (4 Tools Hub)

enum AIProviderKind: String, Codable, CaseIterable, Identifiable {
    case claude
    case codex
    case antigravity
    case gemini

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .gemini: return "Gemini CLI"
        }
    }

    var cliName: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .antigravity: return "agy"
        case .gemini: return "gemini"
        }
    }

    var icon: String {
        switch self {
        case .claude: return "sparkles"
        case .codex: return "terminal.fill"
        case .antigravity: return "atom"
        case .gemini: return "wand.and.stars"
        }
    }

    var loginCommand: String {
        switch self {
        case .claude: return "claude auth login"
        case .codex: return "codex login"
        case .antigravity: return "agy login"
        case .gemini: return "gemini"
        }
    }

    var installHint: String {
        switch self {
        case .claude: return "npm install -g @anthropic-ai/claude-code"
        case .codex: return "npm install -g @openai/codex"
        case .antigravity: return "curl -fsSL https://antigravity.google/cli/install.sh | bash"
        case .gemini: return "npm install -g @google/gemini-cli"
        }
    }
}

// MARK: - Presentation Animations & Overlays

struct OverlayAnimation: Identifiable, Codable, Equatable, Hashable {
    var id: String = UUID().uuidString
    var type: String = "callout"       // lower_third, callout, chapter, zoom, emoji_pop
    var start: Double = 0.0
    var duration: Double = 3.5
    var title: String = ""
    var subtitle: String? = nil
    var position: String = "bl"        // bl, br, tl, tr, center
    var accent: String = "#FF3B30"
    var zoomX: Double = 0.5
    var zoomY: Double = 0.5
    var zoomScale: Double = 1.18
    var source: String? = nil          // nil = manual, "ai"

    enum CodingKeys: String, CodingKey {
        case id, type, start, duration, title, subtitle, position, accent, source
        case zoomX = "zoom_x"
        case zoomY = "zoom_y"
        case zoomScale = "zoom_scale"
    }

    var end: Double { start + duration }

    static func typeLabel(_ t: String) -> String {
        switch t {
        case "lower_third": return tr("כותרת תחתונה (שם)", "Lower Third")
        case "callout": return tr("כרטיס הדגשה", "Key Callout")
        case "chapter": return tr("כותרת פרק", "Chapter Banner")
        case "zoom": return tr("זום על המצגת", "Slide Zoom")
        case "emoji_pop": return tr("פופ אייקון", "Pop Badge")
        default: return t
        }
    }
}

// MARK: - Recording Session & Metadata

struct Marker: Codable, Hashable {
    var type: String   // cut_prev = מחק את המשפט האחרון, mark = סימון
    var time: Double
}

struct SceneEvent: Codable, Hashable, Equatable {
    var time: Double
    var layout: String
}

struct SessionMeta: Codable {
    var startedAt: String?
    var stoppedAt: String?
    var segments: Int?
    var duration: Double?
    var markers: [Marker]?
    var sceneChanges: [SceneEvent]?
    var backgroundAppliedLive: Bool?
    var initialLayout: String?
    var initialTheme: String?
    var initialCamShape: String?
}

struct RecSession: Identifiable, Hashable {
    let url: URL
    var id: String { url.path }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }
    func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: file(name).path) }

    /// הקלטה עם השהיות נשמרת בחלקים (screen_001.mov...) עד שהמנוע מחבר אותם.
    var needsPrepare: Bool {
        (!has("screen.mov") && has("screen_001.mov"))
            || (!has("camera.mov") && has("camera_001.mov"))
            || (!has("mic.wav") && has("mic_001.wav"))
            || !has("edit.json")
    }

    // Built once: the sidebar asks for every title on each render, and DateFormatter is expensive to create.
    private static let folderDateFormatterBox = SendableBox<DateFormatter>({
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter
    }())
    private static let displayDateFormatterBox = SendableBox<DateFormatter>({
        let formatter = DateFormatter()
        formatter.dateFormat = "d.M.yy  HH:mm"
        return formatter
    }())

    var title: String {
        // Collision-suffixed folders ("2026-01-01_10-00-00-2") still show their time.
        let name = String(url.lastPathComponent.prefix(19))
        guard let d = Self.folderDateFormatterBox.value.date(from: name) else { return url.lastPathComponent }
        return Self.displayDateFormatterBox.value.string(from: d)
    }

    var meta: SessionMeta? {
        guard let data = try? Data(contentsOf: file("session.json")) else { return nil }
        return try? JSONDecoder().decode(SessionMeta.self, from: data)
    }

    var markers: [Marker] { meta?.markers ?? [] }
    var sceneChanges: [SceneEvent] { meta?.sceneChanges ?? [] }
}

struct Cut: Codable, Hashable {
    var start: Double
    var end: Double
    var source: String? = nil   // nil = ידני, voice, marker, claude, claude-auto, ai, ai-auto, ai-director
    var reason: String? = nil   // הסבר קצר מה-AI למה החלק נחתך
    var accepted: Bool = true

    enum CodingKeys: String, CodingKey {
        case start, end, source, reason, accepted
    }

    init(start: Double, end: Double, source: String? = nil, reason: String? = nil, accepted: Bool = true) {
        self.start = start
        self.end = end
        self.source = source
        self.reason = reason
        self.accepted = accepted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        accepted = try c.decodeIfPresent(Bool.self, forKey: .accepted) ?? true
    }
}

struct ChapterMark: Identifiable, Codable, Equatable, Hashable {
    var id: String = UUID().uuidString
    var start: Double
    var title: String

    enum CodingKeys: String, CodingKey {
        case id, start, title
    }

    init(id: String = UUID().uuidString, start: Double, title: String) {
        self.id = id
        self.start = start
        self.title = title
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        start = try c.decode(Double.self, forKey: .start)
        title = try c.decode(String.self, forKey: .title)
    }
}

struct SocialClip: Identifiable, Codable, Equatable, Hashable {
    var id: String = UUID().uuidString
    var kind: String = "social"       // "social" (30-60s Reels/TikTok/Shorts) | "story" (10-25s Stories)
    var title: String = ""
    var hook: String = ""
    var reason: String = ""
    var start: Double = 0
    var end: Double = 30
    var score: Int = 85
    var layout: String = "split"      // "split" | "podcast"
    var captionStyle: String = "graffiti"
    var outputFile: String? = nil     // e.g. "clips/social_1.mp4"

    enum CodingKeys: String, CodingKey {
        case id, kind, title, hook, reason, start, end, score, layout
        case captionStyle = "caption_style"
        case outputFile = "output_file"
    }

    var duration: Double { max(0, end - start) }

    init(
        id: String = UUID().uuidString,
        kind: String = "social",
        title: String = "",
        hook: String = "",
        reason: String = "",
        start: Double = 0,
        end: Double = 30,
        score: Int = 85,
        layout: String = "split",
        captionStyle: String = "graffiti",
        outputFile: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.hook = hook
        self.reason = reason
        self.start = start
        self.end = end
        self.score = score
        self.layout = layout
        self.captionStyle = captionStyle
        self.outputFile = outputFile
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "social"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        hook = try c.decodeIfPresent(String.self, forKey: .hook) ?? ""
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        start = try c.decodeIfPresent(Double.self, forKey: .start) ?? 0
        end = try c.decodeIfPresent(Double.self, forKey: .end) ?? 30
        score = try c.decodeIfPresent(Int.self, forKey: .score) ?? 85
        layout = try c.decodeIfPresent(String.self, forKey: .layout) ?? "split"
        captionStyle = try c.decodeIfPresent(String.self, forKey: .captionStyle) ?? "graffiti"
        outputFile = try c.decodeIfPresent(String.self, forKey: .outputFile)
    }
}

/// Decodes a field and falls back to nil when it is missing or has the wrong type, so one bad
/// value in a hand-edited or older file cannot discard the rest of the document.
private extension KeyedDecodingContainer {
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }

    /// Arrays drop the elements that fail to decode instead of failing as a whole.
    func lenientArray<T: Decodable>(_ type: T.Type, _ key: Key) -> [T]? {
        guard contains(key), var list = try? nestedUnkeyedContainer(forKey: key) else { return nil }
        var result: [T] = []
        while !list.isAtEnd {
            if let item = try? list.decode(T.self) {
                result.append(item)
            } else {
                _ = try? list.decode(DiscardedValue.self)
            }
        }
        return result
    }
}

private struct DiscardedValue: Decodable {
    init(from decoder: Decoder) throws {}
}

/// הגדרות עריכה של הקלטה. נשמר ב edit.json ומנוע העיבוד קורא אותו.
struct EditState: Codable, Equatable {
    var layout = "loom"
    var stageTheme = "midnight"
    var camShape = "circle"
    var screenPadding = 0.0
    var screenRadius = 18.0
    var fps = 30
    var includeSystemAudio = true
    var sfxEnabled = true
    var musicBed = true
    var aiProvider = "claude"

    var lang = "he"
    var captions = true
    var captionStyle = "graffiti"
    var removeSilence = true
    var enhance = true
    var voiceCommands = true
    var claudeAuto = true
    var camX = 0.86
    var camY = 0.78
    var camSize = 0.25
    var trimStart = 0.0
    var trimEnd: Double? = nil
    var cuts: [Cut] = []
    var animations: [OverlayAnimation] = []
    var sceneChanges: [SceneEvent] = []
    var chapters: [ChapterMark] = []
    var clips: [SocialClip] = []
    var aiSummary: String? = nil
    var intro: String? = nil
    var outro: String? = nil
    var logo: String? = nil
    var logoPos = "tr"
    var logoSize = 0.12
    var logoOpacity = 0.85
    var background = "none"
    var backgroundBlur = 0.85
    var backgroundPreset = "ocean"
    var backgroundImage: String? = nil

    enum CodingKeys: String, CodingKey {
        case layout, lang, captions, enhance, cuts, animations, chapters, clips, intro, outro, logo, background, fps
        case stageTheme = "stage_theme"
        case camShape = "cam_shape"
        case screenPadding = "screen_padding"
        case screenRadius = "screen_radius"
        case includeSystemAudio = "include_system_audio"
        case sfxEnabled = "sfx_enabled"
        case musicBed = "music_bed"
        case aiProvider = "ai_provider"
        case aiSummary = "ai_summary"
        case captionStyle = "caption_style"
        case removeSilence = "remove_silence"
        case voiceCommands = "voice_commands"
        case claudeAuto = "claude_auto"
        case camX = "cam_x", camY = "cam_y", camSize = "cam_size"
        case trimStart = "trim_start", trimEnd = "trim_end"
        case sceneChanges = "scene_changes"
        case logoPos = "logo_pos", logoSize = "logo_size", logoOpacity = "logo_opacity"
        case backgroundBlur = "background_blur"
        case backgroundPreset = "background_preset"
        case backgroundImage = "background_image"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var e = EditState()
        e.layout = c.lenient(String.self, .layout) ?? e.layout
        e.stageTheme = c.lenient(String.self, .stageTheme) ?? e.stageTheme
        e.camShape = c.lenient(String.self, .camShape) ?? e.camShape
        e.screenPadding = c.lenient(Double.self, .screenPadding) ?? e.screenPadding
        e.screenRadius = c.lenient(Double.self, .screenRadius) ?? e.screenRadius
        e.fps = c.lenient(Int.self, .fps) ?? e.fps
        e.includeSystemAudio = c.lenient(Bool.self, .includeSystemAudio) ?? e.includeSystemAudio
        e.sfxEnabled = c.lenient(Bool.self, .sfxEnabled) ?? e.sfxEnabled
        e.musicBed = c.lenient(Bool.self, .musicBed) ?? e.musicBed
        e.aiProvider = c.lenient(String.self, .aiProvider) ?? e.aiProvider
        e.lang = c.lenient(String.self, .lang) ?? e.lang
        e.captions = c.lenient(Bool.self, .captions) ?? e.captions
        e.captionStyle = c.lenient(String.self, .captionStyle) ?? e.captionStyle
        e.removeSilence = c.lenient(Bool.self, .removeSilence) ?? e.removeSilence
        e.enhance = c.lenient(Bool.self, .enhance) ?? e.enhance
        e.voiceCommands = c.lenient(Bool.self, .voiceCommands) ?? e.voiceCommands
        e.claudeAuto = c.lenient(Bool.self, .claudeAuto) ?? e.claudeAuto
        e.camX = c.lenient(Double.self, .camX) ?? e.camX
        e.camY = c.lenient(Double.self, .camY) ?? e.camY
        e.camSize = c.lenient(Double.self, .camSize) ?? e.camSize
        e.trimStart = c.lenient(Double.self, .trimStart) ?? e.trimStart
        e.trimEnd = c.lenient(Double.self, .trimEnd)
        e.cuts = c.lenientArray(Cut.self, .cuts) ?? e.cuts
        e.animations = c.lenientArray(OverlayAnimation.self, .animations) ?? e.animations
        e.sceneChanges = c.lenientArray(SceneEvent.self, .sceneChanges) ?? e.sceneChanges
        e.chapters = c.lenientArray(ChapterMark.self, .chapters) ?? e.chapters
        e.clips = c.lenientArray(SocialClip.self, .clips) ?? e.clips
        e.aiSummary = c.lenient(String.self, .aiSummary)
        e.intro = c.lenient(String.self, .intro)
        e.outro = c.lenient(String.self, .outro)
        e.logo = c.lenient(String.self, .logo)
        e.logoPos = c.lenient(String.self, .logoPos) ?? e.logoPos
        e.logoSize = c.lenient(Double.self, .logoSize) ?? e.logoSize
        e.logoOpacity = c.lenient(Double.self, .logoOpacity) ?? e.logoOpacity
        e.background = c.lenient(String.self, .background) ?? e.background
        e.backgroundBlur = c.lenient(Double.self, .backgroundBlur) ?? e.backgroundBlur
        e.backgroundPreset = c.lenient(String.self, .backgroundPreset) ?? e.backgroundPreset
        e.backgroundImage = c.lenient(String.self, .backgroundImage)
        self = e
    }

    mutating func apply(preset: TemplatePreset) {
        layout = preset.layout
        stageTheme = preset.stageTheme
        camShape = preset.camShape
        camX = preset.camX
        camY = preset.camY
        camSize = preset.camSize
        screenPadding = preset.screenPadding
        screenRadius = preset.screenRadius
        captionStyle = preset.captionStyle
    }

    static func load(_ s: RecSession) -> EditState {
        guard let data = try? Data(contentsOf: s.file("edit.json")) else { return EditState() }
        if let e = try? JSONDecoder().decode(EditState.self, from: data) { return e }
        // Unreadable file: keep a copy so the next save does not destroy what could still be recovered.
        SessionFiles.quarantine(s.file("edit.json"))
        return EditState()
    }

    func save(_ s: RecSession) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Atomic: a crash or full disk mid-write must not leave a truncated edit.json behind.
        try? enc.encode(self).write(to: s.file("edit.json"), options: .atomic)
    }

    var backgroundKey: String {
        "\(background)|\(String(format: "%.2f", backgroundBlur))|\(backgroundPreset)|\(backgroundImage ?? "")"
    }
}

struct Segment: Codable, Equatable {
    var start: Double
    var end: Double
    var text: String
}

enum Segments {
    static func load(_ s: RecSession) -> [Segment] {
        guard let data = try? Data(contentsOf: s.file("segments.json")) else { return [] }
        if let segs = try? JSONDecoder().decode([Segment].self, from: data) { return segs }
        SessionFiles.quarantine(s.file("segments.json"))
        return []
    }

    static func save(_ segs: [Segment], _ s: RecSession) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        try? enc.encode(segs).write(to: s.file("segments.json"), options: .atomic)
    }
}

/// Never traps: NaN, infinity and out-of-range values (a corrupt duration) render as 0:00.
func timeString(_ t: Double) -> String {
    let s = t.isFinite ? Int(max(0, min(t, 359_999))) : 0
    return String(format: "%d:%02d", s / 60, s % 60)
}

enum SessionFiles {
    /// Copies an undecodable file next to itself (once per file) so it can be inspected or restored.
    static func quarantine(_ url: URL) {
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".corrupt")
        let files = FileManager.default
        guard !files.fileExists(atPath: backup.path) else { return }
        try? files.copyItem(at: url, to: backup)
    }
}

/// Holds a value that is only read after creation, so it is safe to share across threads.
final class SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
