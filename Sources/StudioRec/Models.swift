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

    var title: String {
        let inF = DateFormatter()
        inF.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        guard let d = inF.date(from: url.lastPathComponent) else { return url.lastPathComponent }
        let outF = DateFormatter()
        outF.dateFormat = "d.M.yy  HH:mm"
        return outF.string(from: d)
    }
}

struct Cut: Codable, Hashable {
    var start: Double
    var end: Double
}

/// הגדרות עריכה של הקלטה. נשמר ב edit.json ומנוע העיבוד קורא אותו.
struct EditState: Codable, Equatable {
    var layout = "loom"
    var lang = "he"
    var captions = true
    var captionStyle = "graffiti"
    var removeSilence = true
    var enhance = true
    var camX = 0.86
    var camY = 0.78
    var camSize = 0.26
    var trimStart = 0.0
    var trimEnd: Double? = nil
    var cuts: [Cut] = []
    var intro: String? = nil
    var outro: String? = nil

    enum CodingKeys: String, CodingKey {
        case layout, lang, captions, enhance, cuts, intro, outro
        case captionStyle = "caption_style"
        case removeSilence = "remove_silence"
        case camX = "cam_x", camY = "cam_y", camSize = "cam_size"
        case trimStart = "trim_start", trimEnd = "trim_end"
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
