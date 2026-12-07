import Foundation
import AppKit

@MainActor
final class Library: ObservableObject {
    @Published var sessions: [RecSession] = []

    func reload() {
        let root = Recorder.rootDir
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        sessions = items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { RecSession(url: $0) }
            .filter { $0.has("screen.mov") || $0.has("mic.wav") }
            .sorted { $0.url.lastPathComponent > $1.url.lastPathComponent }
    }
}

/// מריץ את מנוע העיבוד המקומי ומזרים את הלוג לממשק.
@MainActor
final class EngineRunner: ObservableObject {
    @Published var running = false
    @Published var step = ""
    @Published var log: [String] = []

    private var root: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".studiorec") }
    private var python: URL { root.appendingPathComponent("venv/bin/python3") }
    private var script: URL { root.appendingPathComponent("engine/studiorec_engine.py") }

    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: python.path) && FileManager.default.fileExists(atPath: script.path)
    }

    private let names = ["enhance": "מנקה סאונד", "transcribe": "מתמלל", "render": "מייצא סרטון", "all": "מעבד הכל"]

    func run(_ cmd: String, session: RecSession) {
        guard !running else { return }
        guard isInstalled else {
            log = ["המנוע לא מותקן. הרץ install.sh מתיקיית הריפו."]
            step = "נכשל"
            return
        }
        running = true
        step = names[cmd] ?? cmd
        log = []

        let p = Process()
        p.executableURL = python
        p.arguments = [script.path, cmd, session.url.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "")
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            Task { @MainActor [weak self] in self?.append(s) }
        }
        p.terminationHandler = { proc in
            let ok = proc.terminationStatus == 0
            Task { @MainActor [weak self] in
                pipe.fileHandleForReading.readabilityHandler = nil
                guard let self else { return }
                self.running = false
                self.step = ok ? "הסתיים" : "נכשל. ראה לוג"
                if ok, cmd == "render" || cmd == "all" {
                    NSSound(named: "Glass")?.play()
                }
            }
        }
        do {
            try p.run()
        } catch {
            running = false
            step = "נכשל"
            log.append(error.localizedDescription)
        }
    }

    private func append(_ s: String) {
        let lines = s.replacingOccurrences(of: "\r", with: "\n").split(separator: "\n").map(String.init)
        log.append(contentsOf: lines)
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }
}
