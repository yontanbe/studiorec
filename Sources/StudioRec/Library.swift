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
            .filter { $0.has("screen.mov") || $0.has("mic.wav") || $0.has("screen_001.mov") || $0.has("mic_001.wav") }
            .sorted { $0.url.lastPathComponent > $1.url.lastPathComponent }
    }
}

/// מריץ את מנוע העיבוד המקומי (ועיבוד רקע ב Swift) ומזרים את הלוג לממשק.
@MainActor
final class EngineRunner: ObservableObject {
    @Published var running = false
    @Published var step = ""
    @Published var log: [String] = []
    @Published var lastOK = true

    private var root: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".studiorec") }
    private var python: URL { root.appendingPathComponent("venv/bin/python3") }
    private var script: URL { root.appendingPathComponent("engine/studiorec_engine.py") }

    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: python.path) && FileManager.default.fileExists(atPath: script.path)
    }

    private func name(_ cmd: String) -> String {
        switch cmd {
        case "prepare": return tr("מכין את ההקלטה", "Preparing recording")
        case "enhance": return tr("מנקה סאונד לרמת אולפן", "Studio audio cleanup")
        case "transcribe": return tr("מתמלל", "Transcribing")
        case "autocut": return tr("מחיל פקודות מחיקה", "Applying cut commands")
        case "claude": return tr("Claude עורך", "Claude is editing")
        case "render": return tr("מייצא סרטון", "Exporting video")
        case "all": return tr("מעבד הכל", "Processing everything")
        default: return cmd
        }
    }

    /// מריץ פקודה. אם צריך רקע חדש מאחוריך, מעבד אותו קודם.
    func run(_ cmd: String, session: RecSession, edit: EditState? = nil, args: [String] = []) {
        guard !running else { return }
        if let e = edit, (cmd == "render" || cmd == "all"), needsBackground(session, e) {
            running = true
            log = []
            step = tr("מחליף רקע", "Replacing background")
            let input = session.file("camera.mov"), output = session.file("camera_bg.mov")
            let mode = e.background, img = e.backgroundImage.map { URL(fileURLWithPath: $0) }, key = e.backgroundKey
            Task.detached {
                do {
                    try BackgroundProcessor.process(input: input, output: output, mode: mode, imageURL: img) { p in
                        Task { @MainActor in self.step = tr("מחליף רקע", "Replacing background") + " \(Int(p * 100))%" }
                    }
                    try? key.write(to: session.file("camera_bg.key"), atomically: true, encoding: .utf8)
                    await MainActor.run {
                        self.running = false
                        self.launch(cmd, session: session, args: args)
                    }
                } catch {
                    await MainActor.run {
                        self.running = false
                        self.lastOK = false
                        self.step = tr("החלפת רקע נכשלה", "Background replacement failed")
                        self.log.append(error.localizedDescription)
                    }
                }
            }
            return
        }
        launch(cmd, session: session, args: args)
    }

    private func needsBackground(_ s: RecSession, _ e: EditState) -> Bool {
        guard e.background != "none", s.has("camera.mov") else { return false }
        let key = (try? String(contentsOf: s.file("camera_bg.key"), encoding: .utf8)) ?? ""
        return !s.has("camera_bg.mov") || key != e.backgroundKey
    }

    private func launch(_ cmd: String, session: RecSession, args: [String]) {
        guard isInstalled else {
            log = [tr("מנוע העיבוד לא מותקן. הרץ install.sh מתיקיית הריפו.", "Engine not installed. Run install.sh from the repo.")]
            step = tr("נכשל", "Failed")
            lastOK = false
            return
        }
        running = true
        step = name(cmd)
        if log.count > 200 { log.removeFirst(log.count - 200) }

        let p = Process()
        p.executableURL = python
        p.arguments = [script.path, cmd, session.url.path] + args
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(home)/.local/bin:\(home)/.claude/local:" + (env["PATH"] ?? "")
        env["PYTHONUNBUFFERED"] = "1"
        env["STUDIOREC_UI_LANG"] = L.isEnglish ? "en" : "he"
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
                self.lastOK = ok
                self.step = ok ? tr("הסתיים", "Done") : tr("נכשל. ראה לוג", "Failed. See log")
                if ok, cmd == "render" || cmd == "all" { NSSound(named: "Glass")?.play() }
            }
        }
        do {
            try p.run()
        } catch {
            running = false
            lastOK = false
            step = tr("נכשל", "Failed")
            log.append(error.localizedDescription)
        }
    }

    private func append(_ s: String) {
        let lines = s.replacingOccurrences(of: "\r", with: "\n").split(separator: "\n").map(String.init)
        log.append(contentsOf: lines)
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }
}
