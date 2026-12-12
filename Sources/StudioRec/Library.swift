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
            .filter {
                $0.has("screen.mov") || $0.has("camera.mov") || $0.has("mic.wav")
                    || $0.has("screen_001.mov") || $0.has("camera_001.mov") || $0.has("mic_001.wav")
            }
            .sorted { $0.url.lastPathComponent > $1.url.lastPathComponent }
    }
}

/// מריץ את מנוע העיבוד המקומי (ועיבוד רקע ב-Swift) ומזרים את הלוג לממשק.
@MainActor
final class EngineRunner: ObservableObject {
    @Published var running = false
    @Published var step = ""
    @Published var log: [String] = []
    @Published var lastOK = true
    @Published var activeCommand = ""
    @Published var activeArgs: [String] = []

    private var currentProcess: Process?
    private var bgTask: Task<Void, Never>?
    private var cancelled = false

    private static let providerCommands: Set<String> = [
        "ai_edit", "ai_animate", "ai_director", "ai_clips", "claude", "all", "director_all"
    ]

    private var root: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".studiorec") }
    private var python: URL { root.appendingPathComponent("venv/bin/python3") }
    private var script: URL { root.appendingPathComponent("engine/studiorec_engine.py") }

    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: python.path) && FileManager.default.fileExists(atPath: script.path)
    }

    private func name(_ cmd: String, provider: AIProviderKind?) -> String {
        let aiName = provider?.displayName ?? "AI"
        switch cmd {
        case "prepare": return tr("מכין את ההקלטה", "Preparing recording")
        case "enhance": return tr("מנקה סאונד לרמת אולפן", "Studio audio cleanup")
        case "transcribe": return tr("מתמלל", "Transcribing")
        case "autocut": return tr("מחיל פקודות מחיקה", "Applying cut commands")
        case "ai_edit", "claude": return "\(aiName) " + tr("עורך", "is editing")
        case "ai_animate": return "\(aiName) " + tr("יוצר אנימציות למצגת", "creating presentation animations")
        case "ai_director": return tr("במאי AI מנתח את כל הסרטון", "AI Director analyzing full video")
        case "ai_clips": return tr("בוחר 3 קליפים לרשתות + 3 לסטורי", "Picking 3 social + 3 story clips")
        case "render_clips": return tr("מייצא קליפים לרשתות ולסטורי (9:16)", "Rendering social & story clips (9:16)")
        case "director_all": return tr("קסם AI מלא: סאונד, עריכה, קליפים וייצוא", "Full AI Magic: audio, edit, clips & export")
        case "render": return tr("מייצא סרטון", "Exporting video")
        case "all": return tr("מעבד הכל", "Processing everything")
        default: return cmd
        }
    }

    /// מריץ פקודה. אם נבחר רקע חדש בעורך לאחר ההקלטה, מעבד אותו מקומית לפני הייצוא.
    func run(
        _ cmd: String,
        session: RecSession,
        edit: EditState? = nil,
        provider: AIProviderKind? = nil,
        args: [String] = []
    ) {
        guard !running else { return }
        cancelled = false
        activeCommand = cmd

        var finalArgs = args
        if Self.providerCommands.contains(cmd), let provider, !finalArgs.contains("--provider") {
            finalArgs += ["--provider", provider.rawValue]
        }
        activeArgs = finalArgs

        if let e = edit, ["render", "all", "render_clips", "director_all"].contains(cmd), needsBackground(session, e) {
            running = true
            log = []
            step = tr("מחליף רקע", "Replacing background")
            let input = session.file("camera.mov")
            let output = session.file("camera_bg.mov")
            let key = e.backgroundKey
            let config = BackgroundConfig(
                mode: BackgroundMode(rawValue: e.background) ?? .blur,
                blurStrength: e.backgroundBlur,
                gradientPreset: e.backgroundPreset,
                imagePath: e.backgroundImage
            )

            bgTask = Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try BackgroundProcessor.process(input: input, output: output, config: config) { p in
                        Task { @MainActor [weak self] in
                            guard let self, !self.cancelled else { return }
                            self.step = tr("מחליף רקע", "Replacing background") + " \(Int(p * 100))%"
                        }
                    }
                    try? key.write(to: session.file("camera_bg.key"), atomically: true, encoding: .utf8)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.bgTask = nil
                        if self.cancelled {
                            self.running = false
                            return
                        }
                        self.running = false
                        self.launch(cmd, session: session, provider: provider, args: finalArgs)
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.bgTask = nil
                        self.running = false
                        self.activeCommand = ""
                        self.activeArgs = []
                        self.lastOK = false
                        self.step = self.cancelled
                            ? tr("בוטל", "Cancelled")
                            : tr("החלפת רקע נכשלה", "Background replacement failed")
                        if !self.cancelled {
                            self.log.append(error.localizedDescription)
                        }
                    }
                }
            }
            return
        }

        launch(cmd, session: session, provider: provider, args: finalArgs)
    }

    func cancel() {
        guard running else { return }
        cancelled = true
        bgTask?.cancel()
        bgTask = nil
        if let proc = currentProcess, proc.isRunning {
            proc.terminate()
        }
        currentProcess = nil
        running = false
        activeCommand = ""
        activeArgs = []
        lastOK = false
        step = tr("בוטל", "Cancelled")
        append(tr("הפעולה בוטלה על ידי המשתמש.", "Cancelled by user."))
    }

    private func needsBackground(_ s: RecSession, _ e: EditState) -> Bool {
        guard e.background != "none",
              !(s.meta?.backgroundAppliedLive == true && e.background == "none"),
              s.has("camera.mov") else { return false }
        let key = (try? String(contentsOf: s.file("camera_bg.key"), encoding: .utf8)) ?? ""
        return !s.has("camera_bg.mov") || key != e.backgroundKey
    }

    private func launch(_ cmd: String, session: RecSession, provider: AIProviderKind?, args: [String]) {
        guard isInstalled else {
            log = [tr("מנוע העיבוד לא מותקן. הרץ install.sh מתיקיית הריפו.", "Engine not installed. Run install.sh from the repo.")]
            step = tr("נכשל", "Failed")
            activeCommand = ""
            activeArgs = []
            lastOK = false
            return
        }

        running = true
        step = name(cmd, provider: provider)
        if log.count > 200 { log.removeFirst(log.count - 200) }

        let p = Process()
        p.executableURL = python
        p.arguments = [script.path, cmd, session.url.path] + args
        p.standardInput = FileHandle.nullDevice

        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extraPath = [
            "/opt/homebrew/opt/ffmpeg-full/bin",
            "/usr/local/opt/ffmpeg-full/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.claude/local",
            "\(home)/.npm-global/bin",
            "\(home)/.bun/bin"
        ].joined(separator: ":")
        env["PATH"] = extraPath + ":" + (env["PATH"] ?? "/usr/bin:/bin")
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
                if self.currentProcess === proc {
                    self.currentProcess = nil
                }
                self.running = false
                self.activeCommand = ""
                self.activeArgs = []
                if self.cancelled {
                    self.lastOK = false
                    self.step = tr("בוטל", "Cancelled")
                } else {
                    self.lastOK = ok
                    self.step = ok ? tr("הסתיים", "Done") : tr("נכשל. ראה לוג", "Failed. See log")
                    if ok, ["render", "all", "render_clips", "director_all"].contains(cmd) { NSSound(named: "Glass")?.play() }
                }
            }
        }

        currentProcess = p
        do {
            try p.run()
        } catch {
            currentProcess = nil
            running = false
            activeCommand = ""
            activeArgs = []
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
