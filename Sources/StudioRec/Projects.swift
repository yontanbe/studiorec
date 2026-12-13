import Foundation
import SwiftUI

// MARK: - Model

/// A named group of recordings. Recordings stay where they are on disk; membership is by folder name, so
/// deleting or renaming a project can never move, change or delete a recording.
struct Project: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var name: String
    var created: Date
    /// Key into `ProjectStyle.colors`.
    var color: String
    /// SF Symbol name.
    var icon: String
    /// Folder names (`RecSession.projectKey`), most recently added last.
    var sessionIDs: [String]

    init(id: String = UUID().uuidString, name: String, created: Date = Date(),
         color: String = "blue", icon: String = "folder.fill", sessionIDs: [String] = []) {
        self.id = id
        self.name = name
        self.created = created
        self.color = color
        self.icon = icon
        self.sessionIDs = sessionIDs
    }

    enum CodingKeys: String, CodingKey { case id, name, created, color, icon, sessionIDs }

    /// Lenient: a missing field takes its default; only an unreadable id/name drops the entry.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = (try? c.decode(String.self, forKey: .name)) ?? ""
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.name = name.isEmpty ? "Project" : name
        self.created = (try? c.decode(Date.self, forKey: .created)) ?? Date()
        self.color = (try? c.decode(String.self, forKey: .color)) ?? "blue"
        self.icon = (try? c.decode(String.self, forKey: .icon)) ?? "folder.fill"
        self.sessionIDs = (try? c.decode([String].self, forKey: .sessionIDs)) ?? []
    }
}

enum ProjectStyle {
    static let colors: [(key: String, color: Color)] = [
        ("blue", Color.srRGB(0.29, 0.40, 0.95)), ("violet", Color.srRGB(0.58, 0.40, 0.95)),
        ("green", Color.srRGB(0.20, 0.72, 0.50)), ("orange", Color.srRGB(0.96, 0.62, 0.20)),
        ("pink", Color.srRGB(0.93, 0.36, 0.60)), ("teal", Color.srRGB(0.20, 0.70, 0.78)),
        ("gray", Color.srRGB(0.55, 0.55, 0.60))
    ]
    static let icons = ["folder.fill", "film.stack.fill", "mic.fill", "graduationcap.fill", "briefcase.fill",
                        "star.fill", "bolt.fill", "heart.fill", "gamecontroller.fill", "camera.fill"]
    static func color(_ key: String) -> Color { colors.first { $0.key == key }?.color ?? colors[0].color }
}

extension RecSession {
    /// Stable membership key: the folder name, independent of where the library root lives.
    var projectKey: String { url.lastPathComponent }
}

// MARK: - Store

@MainActor
final class ProjectStore: ObservableObject {
    static let shared = ProjectStore()

    /// Virtual project that shows every recording. Never stored.
    static let allID = "all"

    @Published private(set) var projects: [Project] = []
    /// `allID` or a real project id. New recordings go to this project (or the first real one when it is `allID`).
    @Published private(set) var currentID: String = ProjectStore.allID
    /// Set when the file on disk was unreadable and was replaced by defaults (a backup was kept).
    @Published private(set) var recoveredFromCorruption = false

    private let fileURL: URL

    init(directory: URL? = nil) {
        let directory = directory ?? Recorder.rootDir
        fileURL = directory.appendingPathComponent("projects.json")
        load()
    }

    // MARK: Derived

    var isAll: Bool { currentID == Self.allID }
    var current: Project? { projects.first { $0.id == currentID } }
    var currentName: String { current?.name ?? tr("כל ההקלטות", "All recordings") }
    func project(_ id: String) -> Project? { projects.first { $0.id == id } }

    /// Project a recording belongs to, if any.
    func projectID(for sessionKey: String) -> String? {
        projects.first { $0.sessionIDs.contains(sessionKey) }?.id
    }

    /// Sessions visible under a project, in the library's own order. `allID` shows everything.
    func sessions(in id: String, from all: [RecSession]) -> [RecSession] {
        guard id != Self.allID, let p = project(id) else { return all }
        let keys = Set(p.sessionIDs)
        return all.filter { keys.contains($0.projectKey) }
    }

    func count(in id: String, from all: [RecSession]) -> Int { sessions(in: id, from: all).count }

    // MARK: Mutations

    @discardableResult
    func create(name: String, color: String = "blue", icon: String = "folder.fill", makeCurrent: Bool = true) -> Project {
        let p = Project(name: Self.cleaned(name), color: color, icon: icon)
        projects.append(p)
        if makeCurrent { currentID = p.id }
        save()
        return p
    }

    func rename(_ id: String, to name: String) {
        guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[i].name = Self.cleaned(name)
        save()
    }

    func setStyle(_ id: String, color: String? = nil, icon: String? = nil) {
        guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
        if let color { projects[i].color = color }
        if let icon { projects[i].icon = icon }
        save()
    }

    /// Removes the project only. Recordings are never touched; they stay in "All recordings".
    func delete(_ id: String) {
        guard projects.contains(where: { $0.id == id }) else { return }
        projects.removeAll { $0.id == id }
        if currentID == id { currentID = Self.allID }
        if projects.isEmpty { projects = [Self.makeDefault()] }
        save()
    }

    func select(_ id: String) {
        guard id == Self.allID || projects.contains(where: { $0.id == id }) else { return }
        currentID = id
        save()
    }

    /// Moves a recording to a project (a recording belongs to at most one). `nil` removes it from all projects.
    func move(_ sessionKey: String, to id: String?) {
        for i in projects.indices { projects[i].sessionIDs.removeAll { $0 == sessionKey } }
        if let id, let i = projects.firstIndex(where: { $0.id == id }) { projects[i].sessionIDs.append(sessionKey) }
        save()
    }

    /// Called when a recording finishes: files it into the current project (or the first one under "All").
    func assignNewSession(_ url: URL) {
        let key = url.lastPathComponent
        guard projectID(for: key) == nil else { return }
        let target = current?.id ?? projects.first?.id
        move(key, to: target)
    }

    // MARK: Persistence

    private struct File: Codable {
        var version = 1
        var projects: [Project]
        var currentID: String?

        init(projects: [Project], currentID: String?) { self.projects = projects; self.currentID = currentID }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = (try? c.decode(Int.self, forKey: .version)) ?? 1
            currentID = try? c.decodeIfPresent(String.self, forKey: .currentID)
            // Per-element tolerance: one bad entry must not discard the rest.
            var list: [Project] = []
            if var arr = try? c.nestedUnkeyedContainer(forKey: .projects) {
                while !arr.isAtEnd {
                    if let p = try? arr.decode(Project.self) { list.append(p) } else { _ = try? arr.decode(AnyDecodable.self) }
                }
            }
            projects = list
        }
        struct AnyDecodable: Decodable { init(from decoder: Decoder) throws {} }
    }

    static func makeDefault() -> Project {
        Project(name: tr("ההקלטות שלי", "My recordings"), color: "blue", icon: "folder.fill")
    }

    private func load() {
        let files = FileManager.default
        guard files.fileExists(atPath: fileURL.path) else {
            projects = [Self.makeDefault()]
            currentID = projects[0].id
            save()
            return
        }
        guard let data = try? Data(contentsOf: fileURL), let file = try? JSONDecoder().decode(File.self, from: data) else {
            quarantine()
            projects = [Self.makeDefault()]
            currentID = projects[0].id
            recoveredFromCorruption = true
            save()
            return
        }
        // Drop duplicate ids; keep the first.
        var seen = Set<String>()
        projects = file.projects.filter { seen.insert($0.id).inserted }
        if projects.isEmpty { projects = [Self.makeDefault()] }
        if let cur = file.currentID, cur == Self.allID || projects.contains(where: { $0.id == cur }) {
            currentID = cur
        } else {
            currentID = projects[0].id
        }
    }

    /// Keeps a uniquely-named copy of an unreadable projects.json so it can be recovered by hand.
    private func quarantine() {
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = fileURL.deletingLastPathComponent().appendingPathComponent("projects.json.corrupt-\(stamp)")
        try? FileManager.default.copyItem(at: fileURL, to: backup)
    }

    private func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .deferredToDate
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? enc.encode(File(projects: projects, currentID: currentID)).write(to: fileURL, options: .atomic)
    }

    private static func cleaned(_ name: String) -> String {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? tr("פרויקט חדש", "New project") : String(t.prefix(60))
    }
}
