import Foundation
import AppKit
import Combine

@MainActor
final class Library: ObservableObject {
    @Published var sessions: [RecSession] = []
    /// ids of sessions that already have an exported final.mp4 (read once per reload, not on every render).
    @Published private(set) var exported: Set<String> = []
    private var projectSink: AnyCancellable?

    init() {
        // Views observing the library re-render when the current project (or its membership) changes.
        projectSink = ProjectStore.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }
    }

    /// Sessions in the current project (everything for "All recordings"). Use this in lists instead of `sessions`.
    var visibleSessions: [RecSession] {
        ProjectStore.shared.sessions(in: ProjectStore.shared.currentID, from: sessions)
    }

    func reload() {
        let root = Recorder.rootDir
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let loaded = items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { RecSession(url: $0) }
            .filter {
                $0.has("screen.mov") || $0.has("camera.mov") || $0.has("mic.wav")
                    || $0.has("screen_001.mov") || $0.has("camera_001.mov") || $0.has("mic_001.wav")
            }
            .sorted { $0.url.lastPathComponent > $1.url.lastPathComponent }
        let done = Set(loaded.filter { $0.has("final.mp4") }.map(\.id))
        if loaded != sessions { sessions = loaded }
        if done != exported { exported = done }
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
    /// Bumped by every run and every cancel; completions from an older run compare it and do nothing.
    private var runToken = 0
    private var watchdog: Task<Void, Never>?
    private var lastOutputAt = Date()

    /// A job that prints nothing for this long is considered hung (a CLI waiting on a login prompt, a dead network call).
    private static let idleLimit: TimeInterval = 30 * 60

    private static let providerCommands: Set<String> = [
        "ai_edit", "ai_animate", "ai_director", "ai_clips", "claude", "all", "director_all"
    ]

    init() { AppLifecycle.engine = self }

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
        case "export_audio": return tr("מייצא MP3 לפודקאסט", "Exporting podcast MP3")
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
        runToken += 1
        let token = runToken
        activeCommand = cmd

        var finalArgs = args
        if Self.providerCommands.contains(cmd), let provider, !finalArgs.contains("--provider") {
            finalArgs += ["--provider", provider.rawValue]
        }
        activeArgs = finalArgs

        if let e = edit, ["render", "all", "render_clips", "director_all"].contains(cmd), needsBackground(session, e) {
            running = true
            lastOutputAt = Date()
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
                            guard let self, self.runToken == token, !self.cancelled else { return }
                            self.step = tr("מחליף רקע", "Replacing background") + " \(Int(max(0, min(1, p)) * 100))%"
                        }
                    }
                    try Task.checkCancellation()
                    try? key.write(to: session.file("camera_bg.key"), atomically: true, encoding: .utf8)
                    await MainActor.run { [weak self] in
                        guard let self, self.runToken == token else { return }
                        self.bgTask = nil
                        self.running = false
                        guard !self.cancelled else { return }
                        self.launch(cmd, session: session, provider: provider, args: finalArgs, token: token)
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        // A cancelled or superseded run was already reported by cancel().
                        guard let self, self.runToken == token else { return }
                        self.bgTask = nil
                        self.running = false
                        self.activeCommand = ""
                        self.activeArgs = []
                        self.lastOK = false
                        self.step = tr("החלפת רקע נכשלה", "Background replacement failed")
                        self.append(error.localizedDescription)
                    }
                }
            }
            return
        }

        launch(cmd, session: session, provider: provider, args: finalArgs, token: token)
    }

    func cancel() {
        guard running else { return }
        cancelled = true
        runToken += 1
        bgTask?.cancel()
        bgTask = nil
        watchdog?.cancel()
        watchdog = nil
        if let proc = currentProcess { ProcessTree.terminate(proc) }
        currentProcess = nil
        running = false
        activeCommand = ""
        activeArgs = []
        lastOK = false
        step = tr("בוטל", "Cancelled")
        append(tr("הפעולה בוטלה על ידי המשתמש.", "Cancelled by user."))
    }

    /// Called when the app quits: nothing the engine started may outlive StudioRec.
    func shutdown() {
        runToken += 1
        bgTask?.cancel()
        watchdog?.cancel()
        if let proc = currentProcess { ProcessTree.terminateAndWait(proc) }
        currentProcess = nil
    }

    private func needsBackground(_ s: RecSession, _ e: EditState) -> Bool {
        guard e.background != "none",
              !(s.meta?.backgroundAppliedLive == true && e.background == "none"),
              s.has("camera.mov") else { return false }
        let key = (try? String(contentsOf: s.file("camera_bg.key"), encoding: .utf8)) ?? ""
        return !s.has("camera_bg.mov") || key != e.backgroundKey
    }

    private func launch(_ cmd: String, session: RecSession, provider: AIProviderKind?, args: [String], token: Int) {
        guard isInstalled else {
            log = [tr("מנוע העיבוד לא מותקן. הרץ install.sh מתיקיית הריפו.", "Engine not installed. Run install.sh from the repo.")]
            step = tr("נכשל", "Failed")
            activeCommand = ""
            activeArgs = []
            lastOK = false
            return
        }

        running = true
        lastOutputAt = Date()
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

        let output = EngineOutput { [weak self] lines in
            // Coalesced on the main queue: a chatty child costs one UI update per interval, not one per chunk.
            MainActor.assumeIsolated {
                guard let self, self.runToken == token else { return }
                self.lastOutputAt = Date()
                self.append(lines)
            }
        }
        let endOfOutput = DispatchSemaphore(value: 0)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                endOfOutput.signal()
            } else {
                output.feed(data)
            }
        }
        p.terminationHandler = { [weak self] proc in
            let ok = proc.terminationStatus == 0
            // Let the last lines (usually the error) arrive; a grandchild holding the pipe open must not stall this.
            _ = endOfOutput.wait(timeout: .now() + 2)
            pipe.fileHandleForReading.readabilityHandler = nil
            output.finish()
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.runToken == token, self.currentProcess === proc else { return }
                    self.currentProcess = nil
                    self.watchdog?.cancel()
                    self.watchdog = nil
                    self.running = false
                    self.activeCommand = ""
                    self.activeArgs = []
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
            pipe.fileHandleForReading.readabilityHandler = nil
            currentProcess = nil
            running = false
            activeCommand = ""
            activeArgs = []
            lastOK = false
            step = tr("נכשל", "Failed")
            append(error.localizedDescription)
            return
        }
        startWatchdog(for: p, token: token)
    }

    private func startWatchdog(for proc: Process, token: Int) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self, self.runToken == token, self.currentProcess === proc else { return }
                if Date().timeIntervalSince(self.lastOutputAt) > Self.idleLimit {
                    self.append(tr("התהליך לא הגיב יותר מדי זמן ונעצר.", "The job stopped responding and was stopped."))
                    ProcessTree.terminate(proc)
                    return
                }
            }
        }
    }

    private func append(_ s: String) {
        append([s])
    }

    private func append(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        log.append(contentsOf: lines)
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }
}

/// Splits raw child output into lines without ever dropping bytes: newlines are found on the byte level
/// (so a multi-byte character cut by a chunk boundary survives), and one endless line is chopped.
private final class EngineOutput: @unchecked Sendable {
    private static let maxLineBytes = 2_000
    private static let flushInterval: DispatchTimeInterval = .milliseconds(120)
    private static let maxBufferedLines = 400

    private let lock = NSLock()
    private var pending = Data()
    private var ready: [String] = []
    private var flushScheduled = false
    private let deliver: @Sendable ([String]) -> Void

    init(deliver: @escaping @Sendable ([String]) -> Void) { self.deliver = deliver }

    func feed(_ data: Data) {
        lock.lock()
        pending.append(data)
        while let newline = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            emitLine(pending[pending.startIndex..<newline])
            pending.removeSubrange(pending.startIndex...newline)
        }
        while pending.count > Self.maxLineBytes {
            emitLine(pending.prefix(Self.maxLineBytes))
            pending.removeFirst(Self.maxLineBytes)
        }
        scheduleFlushLocked()
        lock.unlock()
    }

    /// Emits what is left (the last line may have no newline) and delivers everything now.
    func finish() {
        lock.lock()
        if !pending.isEmpty { emitLine(pending) }
        pending.removeAll()
        let lines = ready
        ready.removeAll()
        lock.unlock()
        if !lines.isEmpty { DispatchQueue.main.async { [deliver] in deliver(lines) } }
    }

    private func emitLine(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        ready.append(String(decoding: bytes, as: UTF8.self))
        if ready.count > Self.maxBufferedLines { ready.removeFirst(ready.count - Self.maxBufferedLines) }
    }

    private func scheduleFlushLocked() {
        guard !flushScheduled, !ready.isEmpty else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.flushInterval) { [self] in
            lock.lock()
            flushScheduled = false
            let lines = ready
            ready.removeAll()
            lock.unlock()
            if !lines.isEmpty { deliver(lines) }
        }
    }
}

/// Child processes of the engine (ffmpeg, whisper, an AI CLI) are not reached by terminating the Python parent alone.
enum ProcessTree {
    /// SIGTERM to the process and everything below it, then SIGKILL for whatever is still alive a moment later.
    static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        let pids = descendants(of: process.processIdentifier) + [process.processIdentifier]
        pids.forEach { kill($0, SIGTERM) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
            for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
    }

    /// Synchronous variant for app quit.
    static func terminateAndWait(_ process: Process) {
        guard process.isRunning else { return }
        let pids = descendants(of: process.processIdentifier) + [process.processIdentifier]
        pids.forEach { kill($0, SIGTERM) }
        usleep(300_000)
        for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    private static func descendants(of root: pid_t) -> [pid_t] {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,ppid="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        var children: [pid_t: [pid_t]] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 2, let pid = pid_t(parts[0]), let parent = pid_t(parts[1]) else { continue }
            children[parent, default: []].append(pid)
        }
        var result: [pid_t] = []
        var queue = children[root] ?? []
        while let pid = queue.popLast(), result.count < 512 {
            result.append(pid)
            queue.append(contentsOf: children[pid] ?? [])
        }
        return result
    }
}
