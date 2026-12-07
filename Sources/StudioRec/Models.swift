import Foundation

struct DeviceOption: Identifiable, Hashable {
    let id: String
    let name: String
}

struct RecSession: Identifiable, Hashable {
    let url: URL
    var id: String { url.path }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }
    func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: file(name).path) }

    /// הקלטה עם השהיות נשמרת בחלקים (screen_001.mov...) עד שהמנוע מחבר אותם.
    var needsPrepare: Bool {
        (!has("screen.mov") && has("screen_001.mov")) || (!has("mic.wav") && has("mic_001.wav")) || !has("edit.json")
    }

    var title: String {
        let inF = DateFormatter()
        inF.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        guard let d = inF.date(from: url.lastPathComponent) else { return url.lastPathComponent }
        let outF = DateFormatter()
        outF.dateFormat = "d.M.yy  HH:mm"
        return outF.string(from: d)
    }

    var markers: [Marker] {
        guard let data = try? Data(contentsOf: file("session.json")),
              let meta = try? JSONDecoder().decode(SessionMeta.self, from: data) else { return [] }
        return meta.markers ?? []
    }
}

struct Marker: Codable, Hashable {
    var type: String   // cut_prev = מחק את המשפט האחרון, mark = סימון
    var time: Double
}

struct SessionMeta: Codable {
    var markers: [Marker]?
}

struct Cut: Codable, Hashable {
    var start: Double
    var end: Double
    var source: String? = nil   // nil = ידני, voice, marker, claude, claude-auto
}

/// הגדרות עריכה של הקלטה. נשמר ב edit.json ומנוע העיבוד קורא אותו.
struct EditState: Codable, Equatable {
    var layout = "loom"
    var lang = "he"
    var captions = true
    var captionStyle = "graffiti"
    var removeSilence = true
    var enhance = true
    var voiceCommands = true
    var claudeAuto = false
    var camX = 0.86
    var camY = 0.78
    var camSize = 0.26
    var trimStart = 0.0
    var trimEnd: Double? = nil
    var cuts: [Cut] = []
    var intro: String? = nil
    var outro: String? = nil
    var logo: String? = nil
    var logoPos = "tr"
    var logoSize = 0.12
    var logoOpacity = 0.85
    var background = "none"
    var backgroundImage: String? = nil

    enum CodingKeys: String, CodingKey {
        case layout, lang, captions, enhance, cuts, intro, outro, logo, background
        case captionStyle = "caption_style"
        case removeSilence = "remove_silence"
        case voiceCommands = "voice_commands"
        case claudeAuto = "claude_auto"
        case camX = "cam_x", camY = "cam_y", camSize = "cam_size"
        case trimStart = "trim_start", trimEnd = "trim_end"
        case logoPos = "logo_pos", logoSize = "logo_size", logoOpacity = "logo_opacity"
        case backgroundImage = "background_image"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var e = EditState()
        e.layout = try c.decodeIfPresent(String.self, forKey: .layout) ?? e.layout
        e.lang = try c.decodeIfPresent(String.self, forKey: .lang) ?? e.lang
        e.captions = try c.decodeIfPresent(Bool.self, forKey: .captions) ?? e.captions
        e.captionStyle = try c.decodeIfPresent(String.self, forKey: .captionStyle) ?? e.captionStyle
        e.removeSilence = try c.decodeIfPresent(Bool.self, forKey: .removeSilence) ?? e.removeSilence
        e.enhance = try c.decodeIfPresent(Bool.self, forKey: .enhance) ?? e.enhance
        e.voiceCommands = try c.decodeIfPresent(Bool.self, forKey: .voiceCommands) ?? e.voiceCommands
        e.claudeAuto = try c.decodeIfPresent(Bool.self, forKey: .claudeAuto) ?? e.claudeAuto
        e.camX = try c.decodeIfPresent(Double.self, forKey: .camX) ?? e.camX
        e.camY = try c.decodeIfPresent(Double.self, forKey: .camY) ?? e.camY
        e.camSize = try c.decodeIfPresent(Double.self, forKey: .camSize) ?? e.camSize
        e.trimStart = try c.decodeIfPresent(Double.self, forKey: .trimStart) ?? e.trimStart
        e.trimEnd = try c.decodeIfPresent(Double.self, forKey: .trimEnd)
        e.cuts = try c.decodeIfPresent([Cut].self, forKey: .cuts) ?? e.cuts
        e.intro = try c.decodeIfPresent(String.self, forKey: .intro)
        e.outro = try c.decodeIfPresent(String.self, forKey: .outro)
        e.logo = try c.decodeIfPresent(String.self, forKey: .logo)
        e.logoPos = try c.decodeIfPresent(String.self, forKey: .logoPos) ?? e.logoPos
        e.logoSize = try c.decodeIfPresent(Double.self, forKey: .logoSize) ?? e.logoSize
        e.logoOpacity = try c.decodeIfPresent(Double.self, forKey: .logoOpacity) ?? e.logoOpacity
        e.background = try c.decodeIfPresent(String.self, forKey: .background) ?? e.background
        e.backgroundImage = try c.decodeIfPresent(String.self, forKey: .backgroundImage)
        self = e
    }

    static func load(_ s: RecSession) -> EditState {
        guard let data = try? Data(contentsOf: s.file("edit.json")),
              let e = try? JSONDecoder().decode(EditState.self, from: data) else { return EditState() }
        return e
    }

    func save(_ s: RecSession) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(self).write(to: s.file("edit.json"))
    }

    var backgroundKey: String { "\(background)|\(backgroundImage ?? "")" }
}

struct Segment: Codable, Equatable {
    var start: Double
    var end: Double
    var text: String
}

enum Segments {
    static func load(_ s: RecSession) -> [Segment] {
        guard let data = try? Data(contentsOf: s.file("segments.json")),
              let segs = try? JSONDecoder().decode([Segment].self, from: data) else { return [] }
        return segs
    }

    static func save(_ segs: [Segment], _ s: RecSession) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        try? enc.encode(segs).write(to: s.file("segments.json"))
    }
}

func timeString(_ t: Double) -> String {
    let s = max(0, Int(t))
    return String(format: "%d:%02d", s / 60, s % 60)
}
