import Foundation
import SwiftUI
import AppKit
import AVFoundation

/// מנהל חיבורים וסטטוס עבור 4 כלי ה-AI המקומיים (Claude Code, Codex, Antigravity, Gemini CLI).
/// StudioRec משתמש בחשבונות שכבר מחוברים אצלך במחשב — בלי הדבקת טוקנים או מפתחות API באפליקציה.
@MainActor
final class AIAuthManager: ObservableObject {
    struct ProviderStatus: Equatable {
        var installed: Bool = false
        var authenticated: Bool = false
        var detail: String = ""
        var binaryPath: String? = nil
    }

    private static let selectedKey = "selectedAIProvider"

    @Published var statuses: [AIProviderKind: ProviderStatus] = [:]
    @Published var selectedProvider: AIProviderKind
    @Published var checking: Bool = false

    init() {
        if let raw = UserDefaults.standard.string(forKey: Self.selectedKey),
           let saved = AIProviderKind(rawValue: raw) {
            self.selectedProvider = saved
        } else {
            self.selectedProvider = .claude
        }
    }

    var connectedCount: Int {
        AIProviderKind.allCases.filter { statuses[$0]?.authenticated == true }.count
    }

    func status(for provider: AIProviderKind) -> ProviderStatus {
        if let st = statuses[provider] { return st }
        return ProviderStatus(
            installed: false,
            authenticated: false,
            detail: checking ? tr("בודק...", "Checking...") : tr("ממתין לבדיקה", "Not checked yet"),
            binaryPath: nil
        )
    }

    func select(_ provider: AIProviderKind) {
        selectedProvider = provider
        UserDefaults.standard.set(provider.rawValue, forKey: Self.selectedKey)
    }

    func refreshAll() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }

        let results = await Task.detached(priority: .userInitiated) { () -> [AIProviderKind: ProviderStatus] in
            await withTaskGroup(of: (AIProviderKind, ProviderStatus).self) { group in
                for kind in AIProviderKind.allCases {
                    group.addTask {
                        (kind, Self.checkProvider(kind))
                    }
                }
                var map: [AIProviderKind: ProviderStatus] = [:]
                for await (kind, st) in group {
                    map[kind] = st
                }
                return map
            }
        }.value

        statuses = results

        // אם המשתמש עוד לא בחר כלי ידנית והברירת-מחדל לא מחוברת, נבחר בכלי המחובר הראשון.
        if UserDefaults.standard.string(forKey: Self.selectedKey) == nil,
           statuses[selectedProvider]?.authenticated != true,
           let firstReady = AIProviderKind.allCases.first(where: { statuses[$0]?.authenticated == true }) {
            selectedProvider = firstReady
        }
    }

    /// בדיקת חיבור מהירה לספק בודד עם הודעת סטטוס ברורה למשתמש.
    func testConnection(for provider: AIProviderKind) async -> (Bool, String) {
        let fresh = await Task.detached(priority: .userInitiated) {
            Self.checkProvider(provider)
        }.value

        statuses[provider] = fresh

        if fresh.authenticated {
            let detail = fresh.detail.isEmpty ? tr("מחובר", "Connected") : fresh.detail
            return (true, tr("חיבור תקין: \(detail)", "Connection verified: \(detail)"))
        }
        if fresh.installed {
            return (
                false,
                tr("ה-CLI מותקן אך נדרשת התחברות (\(provider.loginCommand))",
                   "CLI installed, sign-in required (\(provider.loginCommand))")
            )
        }
        return (
            false,
            tr("\(provider.cliName) לא מותקן במחשב — התקן עם: \(provider.installHint)",
               "\(provider.cliName) is not installed — install via: \(provider.installHint)")
        )
    }

    func openLoginInTerminal(for provider: AIProviderKind) {
        let current = statuses[provider]
        let isInstalled = current?.installed == true || Self.findBinary(for: provider) != nil
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let pathPrefix = "/opt/homebrew/bin:/usr/local/bin:\(home)/.local/bin:\(home)/.claude/local:\(home)/.npm-global/bin:\(home)/.bun/bin"

        var lines: [String] = [
            "#!/bin/zsh",
            "export PATH=\"\(pathPrefix):$PATH\"",
            "clear",
            "echo \"=== StudioRec — \(provider.displayName) ===\"",
            "echo \"\""
        ]

        if isInstalled {
            lines.append("echo \"Running: \(provider.loginCommand)\"")
            lines.append("echo \"\"")
            lines.append(provider.loginCommand)
        } else if provider.installHint.hasPrefix("http") {
            lines.append("echo \"\(provider.displayName) (\(provider.cliName)) is not installed on this Mac.\"")
            lines.append("echo \"Download / install from: \(provider.installHint)\"")
            lines.append("echo \"\"")
            lines.append("read -q \"REPLY?Open \(provider.installHint) in browser? [y/N] \"")
            lines.append("echo \"\"")
            lines.append("if [[ \"$REPLY\" == [Yy] ]]; then open \"\(provider.installHint)\"; fi")
        } else {
            lines.append("echo \"\(provider.displayName) (\(provider.cliName)) is not installed on this Mac.\"")
            lines.append("echo \"Install command: \(provider.installHint)\"")
            lines.append("echo \"\"")
            lines.append("read -q \"REPLY?Install now and run login? [y/N] \"")
            lines.append("echo \"\"")
            lines.append("if [[ \"$REPLY\" == [Yy] ]]; then")
            lines.append("  \(provider.installHint) && \(provider.loginCommand)")
            lines.append("fi")
        }

        lines.append("echo \"\"")
        lines.append("echo \"Done. Return to StudioRec and click Refresh.\"")

        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("studiorec_auth_\(provider.rawValue).command")
        let content = lines.joined(separator: "\n") + "\n"
        try? content.write(to: scriptURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open([scriptURL], withApplicationAt: terminalURL, configuration: cfg) { _, error in
            if error != nil {
                Task { @MainActor in
                    Self.fallbackAppleScriptTerminal(command: "export PATH=\"\(pathPrefix):$PATH\"; \(isInstalled ? provider.loginCommand : provider.installHint)")
                }
            }
        }
    }

    private static func fallbackAppleScriptTerminal(command: String) {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        if let script = NSAppleScript(source: source) {
            var err: NSDictionary?
            script.executeAndReturnError(&err)
        }
    }

    // MARK: - Non-blocking CLI Checks

    nonisolated static func expandedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.claude/local",
            "\(home)/.npm-global/bin",
            "\(home)/.bun/bin",
            "\(home)/.volta/bin"
        ].joined(separator: ":")
        env["PATH"] = extra + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        return env
    }

    nonisolated private static func findBinary(for provider: AIProviderKind) -> String? {
        let fm = FileManager.default
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let envPath = expandedEnvironment()["PATH"] ?? ""
        var dirs = envPath.split(separator: ":").map(String.init)
        if provider == .antigravity {
            dirs.append("/Applications/Antigravity.app/Contents/Resources/app/bin")
        }
        if provider == .claude {
            dirs.append("\(home)/.claude/local")
        }

        let name = provider.cliName
        for dir in dirs where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(name).path
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    nonisolated private static func checkProvider(_ provider: AIProviderKind) -> ProviderStatus {
        guard let bin = findBinary(for: provider) else {
            return ProviderStatus(
                installed: false,
                authenticated: false,
                detail: tr("לא מותקן — התקן: \(provider.installHint)", "Not installed — \(provider.installHint)"),
                binaryPath: nil
            )
        }

        switch provider {
        case .claude:
            return checkClaude(bin: bin)
        case .codex:
            return checkCodex(bin: bin)
        case .antigravity:
            return checkAntigravity(bin: bin)
        case .gemini:
            return checkGemini(bin: bin)
        }
    }

    nonisolated private static func checkClaude(bin: String) -> ProviderStatus {
        let res = runCLI(binary: bin, arguments: ["auth", "status"], timeout: 6.0)
        let combined = (res.stdout + "\n" + res.stderr).trimmingCharacters(in: .whitespacesAndNewlines)

        if let start = res.stdout.firstIndex(of: "{"),
           let end = res.stdout.lastIndex(of: "}"),
           start <= end,
           let data = String(res.stdout[start...end]).data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let loggedIn = (json["loggedIn"] as? Bool) ?? false
            if loggedIn {
                let email = (json["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let sub = (json["subscriptionType"] as? String) ?? (json["planTier"] as? String)
                var parts: [String] = []
                if let email, !email.isEmpty { parts.append(email) }
                if let sub, !sub.isEmpty { parts.append("(\(sub))") }
                let detail = parts.isEmpty ? tr("מחובר", "Signed in") : parts.joined(separator: " ")
                return ProviderStatus(installed: true, authenticated: true, detail: detail, binaryPath: bin)
            } else {
                return ProviderStatus(
                    installed: true,
                    authenticated: false,
                    detail: tr("מותקן — נדרשת התחברות (claude auth login)", "Installed — sign in required"),
                    binaryPath: bin
                )
            }
        }

        let lower = combined.lowercased()
        if res.exitCode == 0 && (lower.contains("logged in") || lower.contains("\"loggedin\":true")) && !lower.contains("not logged in") {
            return ProviderStatus(installed: true, authenticated: true, detail: tr("מחובר", "Signed in"), binaryPath: bin)
        }
        return ProviderStatus(
            installed: true,
            authenticated: false,
            detail: tr("מותקן — נדרשת התחברות", "Installed — sign in required"),
            binaryPath: bin
        )
    }

    nonisolated private static func checkCodex(bin: String) -> ProviderStatus {
        let res = runCLI(binary: bin, arguments: ["login", "status"], timeout: 6.0)
        let combined = (res.stdout + "\n" + res.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = combined.lowercased()
        if res.exitCode == 0 && lower.contains("logged in") && !lower.contains("not logged in") {
            let firstLine = combined
                .split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? tr("מחובר", "Logged in")
            return ProviderStatus(installed: true, authenticated: true, detail: firstLine, binaryPath: bin)
        }
        return ProviderStatus(
            installed: true,
            authenticated: false,
            detail: tr("מותקן — נדרשת התחברות (codex login)", "Installed — sign in required"),
            binaryPath: bin
        )
    }

    nonisolated private static func checkAntigravity(bin: String) -> ProviderStatus {
        let res = runCLI(binary: bin, arguments: ["login", "--status"], timeout: 6.0)
        let combined = (res.stdout + "\n" + res.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = combined.lowercased()
        let ok = res.exitCode == 0
            && (lower.contains("signed in") || lower.contains("logged in"))
            && !lower.contains("not signed in")
            && !lower.contains("not logged in")

        if ok {
            let line = combined
                .split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? tr("מחובר", "Signed in")
            return ProviderStatus(installed: true, authenticated: true, detail: line, binaryPath: bin)
        }
        return ProviderStatus(
            installed: true,
            authenticated: false,
            detail: tr("מותקן — נדרשת התחברות (agy login)", "Installed — sign in required"),
            binaryPath: bin
        )
    }

    nonisolated private static func checkGemini(bin: String) -> ProviderStatus {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let geminiDir = home.appendingPathComponent(".gemini")
        let env = expandedEnvironment()

        var authDetail: String? = nil

        let googleAccounts = geminiDir.appendingPathComponent("google_accounts.json")
        if let data = try? Data(contentsOf: googleAccounts),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let active = json["active"] as? String,
           !active.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            authDetail = active
        }

        if authDetail == nil {
            let oauthCreds = geminiDir.appendingPathComponent("oauth_creds.json")
            if let attrs = try? fm.attributesOfItem(atPath: oauthCreds.path),
               let size = attrs[.size] as? NSNumber, size.intValue > 2 {
                authDetail = "Google OAuth"
            }
        }

        if authDetail == nil {
            if let key = env["GEMINI_API_KEY"] ?? env["GOOGLE_API_KEY"], !key.isEmpty {
                authDetail = "API Key"
            } else if let envFile = try? String(contentsOf: geminiDir.appendingPathComponent(".env"), encoding: .utf8),
                      envFile.contains("GEMINI_API_KEY") || envFile.contains("GOOGLE_API_KEY") {
                authDetail = "API Key (.env)"
            }
        }

        let verRes = runCLI(binary: bin, arguments: ["--version"], timeout: 5.0)
        if let detail = authDetail {
            let ver = verRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = (!ver.isEmpty && ver.count < 24) ? " · v\(ver)" : ""
            return ProviderStatus(installed: true, authenticated: true, detail: detail + suffix, binaryPath: bin)
        }

        return ProviderStatus(
            installed: true,
            authenticated: false,
            detail: tr("מותקן — הרץ gemini להתחברות", "Installed — run gemini to sign in"),
            binaryPath: bin
        )
    }

    nonisolated static func runCLI(
        binary: String,
        arguments: [String],
        timeout: TimeInterval
    ) -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = arguments
        proc.environment = expandedEnvironment()
        proc.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }

        // Drain both pipes concurrently so a chatty child can never block on a full pipe buffer.
        let drain = DispatchGroup()
        let outBox = PipeDataBox()
        let errBox = PipeDataBox()
        drain.enter()
        DispatchQueue.global(qos: .utility).async {
            outBox.value = outPipe.fileHandleForReading.readDataToEndOfFile()
            drain.leave()
        }
        drain.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.value = errPipe.fileHandleForReading.readDataToEndOfFile()
            drain.leave()
        }

        do {
            try proc.run()
        } catch {
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            return (-1, "", error.localizedDescription)
        }

        let waitResult = sem.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            if proc.isRunning { proc.terminate() }
            _ = drain.wait(timeout: .now() + 2)
            return (-2, "", "Timed out")
        }
        drain.wait()
        let outStr = String(data: outBox.value, encoding: .utf8) ?? ""
        let errStr = String(data: errBox.value, encoding: .utf8) ?? ""
        return (proc.terminationStatus, outStr, errStr)
    }
}

/// Mutable holder used to hand pipe output back from a background drain thread (written once, read after `drain.wait()`).
private final class PipeDataBox: @unchecked Sendable {
    var value = Data()
}

// MARK: - Local Models & Mastering Stack Check

struct ModelCheckInfo: Equatable, Sendable {
    struct LocalModelStatus: Equatable, Identifiable, Sendable {
        let id: String
        let filename: String
        let languageTag: String
        let path: String
        let exists: Bool
        let sizeBytes: Int64

        var formattedSize: String {
            ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
        }
    }

    var ivritModel: LocalModelStatus
    var englishWhisperModel: LocalModelStatus
    var venvExists: Bool
    var venvPath: String
    var pedalboardAvailable: Bool
    var noiseReduceAvailable: Bool
    var deepFilterNetAvailable: Bool
    var ffmpegAvailable: Bool
    var whisperCliAvailable: Bool
    var engineInstalled: Bool

    var allModels: [LocalModelStatus] { [ivritModel, englishWhisperModel] }
    var readyModelsCount: Int { allModels.filter(\.exists).count }

    static func placeholder() -> ModelCheckInfo {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".studiorec")
        let modelsDir = root.appendingPathComponent("models")
        return ModelCheckInfo(
            ivritModel: LocalModelStatus(
                id: "ivrit",
                filename: "ggml-ivrit-turbo.bin",
                languageTag: "he",
                path: modelsDir.appendingPathComponent("ggml-ivrit-turbo.bin").path,
                exists: false,
                sizeBytes: 0
            ),
            englishWhisperModel: LocalModelStatus(
                id: "whisper-en",
                filename: "ggml-large-v3-turbo.bin",
                languageTag: "en",
                path: modelsDir.appendingPathComponent("ggml-large-v3-turbo.bin").path,
                exists: false,
                sizeBytes: 0
            ),
            venvExists: false,
            venvPath: root.appendingPathComponent("venv").path,
            pedalboardAvailable: false,
            noiseReduceAvailable: false,
            deepFilterNetAvailable: false,
            ffmpegAvailable: false,
            whisperCliAvailable: false,
            engineInstalled: false
        )
    }

    nonisolated static func inspect() -> ModelCheckInfo {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let root = home.appendingPathComponent(".studiorec")
        let modelsDir = root.appendingPathComponent("models")

        let ivritURL = modelsDir.appendingPathComponent("ggml-ivrit-turbo.bin")
        let enURL = modelsDir.appendingPathComponent("ggml-large-v3-turbo.bin")

        func checkModel(id: String, filename: String, lang: String, url: URL) -> LocalModelStatus {
            let exists = fm.fileExists(atPath: url.path)
            var bytes: Int64 = 0
            if exists, let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber {
                bytes = size.int64Value
            }
            return LocalModelStatus(
                id: id,
                filename: filename,
                languageTag: lang,
                path: url.path,
                exists: exists && bytes > 0,
                sizeBytes: bytes
            )
        }

        let venvDir = root.appendingPathComponent("venv")
        let pythonURL = venvDir.appendingPathComponent("bin/python3")
        let venvExists = fm.isExecutableFile(atPath: pythonURL.path)

        var pedalboard = false
        var noiseReduce = false
        var deepFilter = false

        if venvExists {
            let probe = "import importlib.util, json; print(json.dumps({m: importlib.util.find_spec(m) is not None for m in ('pedalboard', 'noisereduce', 'deepfilternet')}))"
            let res = AIAuthManager.runCLI(binary: pythonURL.path, arguments: ["-c", probe], timeout: 4.0)
            if res.exitCode == 0,
               let data = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Bool] {
                pedalboard = json["pedalboard"] ?? false
                noiseReduce = json["noisereduce"] ?? false
                deepFilter = json["deepfilternet"] ?? false
            }
        }

        let ffmpegCandidates = [
            "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg",
            "/usr/local/opt/ffmpeg-full/bin/ffmpeg",
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            root.appendingPathComponent("mamba/bin/ffmpeg").path
        ]
        let ffmpegAvailable = ffmpegCandidates.contains { fm.isExecutableFile(atPath: $0) }

        let whisperCandidates = [
            root.appendingPathComponent("bin/whisper-cli").path,
            "/opt/homebrew/bin/whisper-cli",
            "/usr/local/bin/whisper-cli"
        ]
        let whisperCliAvailable = whisperCandidates.contains { fm.isExecutableFile(atPath: $0) }
        let engineInstalled = fm.fileExists(atPath: root.appendingPathComponent("engine/studiorec_engine.py").path)

        return ModelCheckInfo(
            ivritModel: checkModel(id: "ivrit", filename: "ggml-ivrit-turbo.bin", lang: "he", url: ivritURL),
            englishWhisperModel: checkModel(id: "whisper-en", filename: "ggml-large-v3-turbo.bin", lang: "en", url: enURL),
            venvExists: venvExists,
            venvPath: venvDir.path,
            pedalboardAvailable: pedalboard,
            noiseReduceAvailable: noiseReduce,
            deepFilterNetAvailable: deepFilter,
            ffmpegAvailable: ffmpegAvailable,
            whisperCliAvailable: whisperCliAvailable,
            engineInstalled: engineInstalled
        )
    }
}

// MARK: - T3 Code-Style Settings & Accounts Window

enum StudioSettingsTab: String, CaseIterable, Identifiable {
    case providers
    case audio
    case captions
    case general

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .providers: return "cpu"
        case .audio: return "waveform.and.mic"
        case .captions: return "captions.bubble"
        case .general: return "gearshape"
        }
    }

    var accentColor: Color {
        switch self {
        case .providers: return Color(red: 0.96, green: 0.62, blue: 0.28)
        case .audio: return Color(red: 0.26, green: 0.80, blue: 0.62)
        case .captions: return Color(red: 0.45, green: 0.68, blue: 1.00)
        case .general: return Color(red: 0.85, green: 0.34, blue: 0.42)
        }
    }

    func title(isEnglish: Bool) -> String {
        switch self {
        case .providers: return isEnglish ? "AI Providers" : "חשבונות AI"
        case .audio: return isEnglish ? "Studio Audio & SFX" : "סאונד אולפן ו-SFX"
        case .captions: return isEnglish ? "Captions & Models" : "תמלול וכתוביות"
        case .general: return isEnglish ? "Recording & General" : "הקלטה וכללי"
        }
    }

    func subtitle(isEnglish: Bool) -> String {
        switch self {
        case .providers:
            return isEnglish
                ? "Uses your own CLI subscriptions (no API keys required)"
                : "משתמש בחשבונות המנוי האישיים שלך (ללא מפתחות API בתשלום)"
        case .audio:
            return isEnglish
                ? "Broadcast mastering defaults, SFX pack & Apple Voice Isolation"
                : "ברירות מחדל למאסטרינג אולפני, אפקטים קוליים ובידוד קול"
        case .captions:
            return isEnglish
                ? "Local Whisper models status, spoken language & caption style"
                : "מצב מודלי התמלול המקומיים, שפת דיבור וסגנון כתוביות"
        case .general:
            return isEnglish
                ? "Interface language, recordings library & invisible capture privacy"
                : "שפת ממשק, תיקיית הקלטות ואבטחת הסתרה בהקלטה"
        }
    }
}

struct StudioSettingsView: View {
    @EnvironmentObject var aiAuth: AIAuthManager
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: StudioSettingsTab
    let isSheet: Bool

    @State private var modelInfo: ModelCheckInfo = .placeholder()
    @State private var checkingModels = false
    @State private var testingProvider: AIProviderKind? = nil
    @State private var testResults: [AIProviderKind: (ok: Bool, message: String)] = [:]

    @AppStorage("uiLang") private var uiLang = "he"
    @AppStorage("defaultStudioAudio") private var defaultStudioAudio = true
    @AppStorage("defaultSFXEnabled") private var defaultSFXEnabled = true
    @AppStorage("defaultFPS") private var defaultFPS = 30
    @AppStorage("defaultSpokenLang") private var defaultSpokenLang = "he"
    @AppStorage("defaultCaptionStyle") private var defaultCaptionStyle = "graffiti"

    private var isEn: Bool { uiLang == "en" }

    init(initialTab: StudioSettingsTab = .providers, isSheet: Bool = false) {
        self._selectedTab = State(initialValue: initialTab)
        self.isSheet = isSheet
    }

    private func t(_ he: String, _ en: String) -> String {
        isEn ? en : he
    }

    var body: some View {
        HStack(spacing: 0) {
            navigationRail
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(width: 1)
            detailPane
        }
        .frame(minWidth: 780, idealWidth: 850, minHeight: 540, idealHeight: 600)
        .background(Color(red: 0.055, green: 0.058, blue: 0.075))
        .foregroundStyle(.white)
        .environment(\.layoutDirection, isEn ? .leftToRight : .rightToLeft)
        .preferredColorScheme(.dark)
        .onAppear {
            if !isSheet {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        .task {
            if aiAuth.statuses.isEmpty {
                await aiAuth.refreshAll()
            }
            await refreshEnvironmentInfo()
        }
    }

    // MARK: - Left Navigation Rail (T3 Code style)

    private var navigationRail: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.red.opacity(0.18))
                        .frame(width: 34, height: 34)
                    Image(systemName: "record.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.red)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("StudioRec")
                        .font(.headline.weight(.bold))
                    Text(t("הגדרות וחשבונות", "Settings & Accounts"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6)
            .padding(.top, 4)

            VStack(spacing: 4) {
                ForEach(StudioSettingsTab.allCases) { tab in
                    railItem(tab)
                }
            }

            Spacer()

            // Active Summary Footer in Rail
            VStack(alignment: .leading, spacing: 8) {
                Divider().overlay(Color.white.opacity(0.08))

                HStack(spacing: 8) {
                    let selectedStatus = aiAuth.status(for: aiAuth.selectedProvider)
                    Circle()
                        .fill(selectedStatus.authenticated ? Color.green : (selectedStatus.installed ? Color.orange : Color.gray))
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(t("ספק פעיל", "Active Provider"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(aiAuth.selectedProvider.displayName)
                            .font(.caption.weight(.semibold))
                    }
                    Spacer()
                }

                HStack(spacing: 5) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.mint)
                    Text(t("עיבוד מקומי 100% ב-Mac", "100% Local on your Mac"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6)
        }
        .padding(14)
        .frame(width: 222)
        .frame(maxHeight: .infinity)
        .background(Color(red: 0.08, green: 0.084, blue: 0.106))
    }

    private func railItem(_ tab: StudioSettingsTab) -> some View {
        let active = selectedTab == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                selectedTab = tab
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: tab.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(active ? tab.accentColor : .secondary)
                    .frame(width: 20)

                Text(tab.title(isEnglish: isEn))
                    .font(.system(size: 13, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? .white : .white.opacity(0.75))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if tab == .providers {
                    Text("\(aiAuth.connectedCount)/4")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (aiAuth.connectedCount > 0 ? Color.green : Color.orange).opacity(0.18),
                            in: Capsule()
                        )
                        .foregroundStyle(aiAuth.connectedCount > 0 ? Color.green : Color.orange)
                } else if tab == .captions {
                    Circle()
                        .fill(modelInfo.readyModelsCount == 2 ? Color.green : (modelInfo.readyModelsCount > 0 ? Color.orange : Color.gray.opacity(0.5)))
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(active ? Color.white.opacity(0.10) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(active ? Color.white.opacity(0.12) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Right Detail Pane

    private var detailPane: some View {
        VStack(spacing: 0) {
            detailHeader
            Divider().overlay(Color.white.opacity(0.08))

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch selectedTab {
                    case .providers:
                        providersTabContent
                    case .audio:
                        audioTabContent
                    case .captions:
                        captionsTabContent
                    case .general:
                        generalTabContent
                    }
                }
                .padding(22)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var detailHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(selectedTab.accentColor.opacity(0.15))
                    .frame(width: 36, height: 36)
                Image(systemName: selectedTab.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(selectedTab.accentColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(selectedTab.title(isEnglish: isEn))
                    .font(.title3.weight(.bold))
                Text(selectedTab.subtitle(isEnglish: isEn))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if selectedTab == .providers {
                Button {
                    Task {
                        testResults.removeAll()
                        await aiAuth.refreshAll()
                    }
                } label: {
                    HStack(spacing: 6) {
                        if aiAuth.checking {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(t("רענן הכל", "Refresh All"))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(aiAuth.checking)
            } else if selectedTab == .audio || selectedTab == .captions {
                Button {
                    Task { await refreshEnvironmentInfo() }
                } label: {
                    HStack(spacing: 6) {
                        if checkingModels {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(t("בדוק סביבה", "Re-check"))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(checkingModels)
            }

            if isSheet {
                Button(t("סגור", "Done")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .background(Color.white.opacity(0.02))
    }

    // MARK: - Tab 1: AI Providers (T3 Code Style)

    private var providersTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "person.badge.shield.checkmark.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.green)

                VStack(alignment: .leading, spacing: 2) {
                    Text(t("משתמש בחשבונות המנוי האישיים שלך (ללא מפתחות API בתשלום)",
                           "Uses your own CLI subscriptions (no API keys required)"))
                        .font(.callout.weight(.semibold))
                    Text(t("התחבר דרך ה-CLI המקומי של כל ספק. בחר ספק ברירת מחדל לעריכת AI, במאי וקליפים.",
                           "Authenticate through each provider's local CLI. Pick a default provider for AI editing, Director & Clips."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                HStack(spacing: 6) {
                    Circle()
                        .fill(aiAuth.connectedCount > 0 ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(t("\(aiAuth.connectedCount)/4 מחוברים", "\(aiAuth.connectedCount)/4 connected"))
                        .font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.white.opacity(0.06), in: Capsule())
            }
            .padding(14)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.08), lineWidth: 1))

            VStack(spacing: 10) {
                ForEach(AIProviderKind.allCases) { provider in
                    providerCard(provider)
                }
            }
        }
    }

    private func brandAccent(for provider: AIProviderKind) -> Color {
        switch provider {
        case .claude: return Color(red: 0.90, green: 0.49, blue: 0.34)
        case .codex: return Color(red: 0.16, green: 0.78, blue: 0.62)
        case .antigravity: return Color(red: 0.42, green: 0.56, blue: 1.00)
        case .gemini: return Color(red: 0.52, green: 0.69, blue: 1.00)
        }
    }

    private func providerCard(_ provider: AIProviderKind) -> some View {
        let st = aiAuth.status(for: provider)
        let isDefault = aiAuth.selectedProvider == provider
        let accent = brandAccent(for: provider)
        let statusColor: Color = st.authenticated ? .green : (st.installed ? .orange : .gray)
        let isTesting = testingProvider == provider

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11)
                        .fill(accent.opacity(0.16))
                        .frame(width: 42, height: 42)
                    RoundedRectangle(cornerRadius: 11)
                        .stroke(accent.opacity(0.35), lineWidth: 1)
                        .frame(width: 42, height: 42)
                    Image(systemName: provider.icon)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(accent)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(provider.displayName)
                            .font(.headline)

                        Text(provider.cliName)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.white.opacity(0.08), in: Capsule())
                            .foregroundStyle(.secondary)

                        HStack(spacing: 5) {
                            Circle()
                                .fill(statusColor)
                                .frame(width: 7, height: 7)
                            Text(providerStatusBadge(st))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(statusColor)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(statusColor.opacity(0.14), in: Capsule())
                    }

                    Text(st.detail)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        Text(st.binaryPath != nil ? "CLI:" : t("התקנה:", "Install:"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(st.binaryPath ?? provider.installHint)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .environment(\.layoutDirection, .leftToRight)
                            .textSelection(.enabled)
                    }
                }

                Spacer(minLength: 8)

                // Radio / toggle pill for Default Provider
                Button {
                    aiAuth.select(provider)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isDefault ? "largecircle.fill.circle" : "circle")
                            .font(.system(size: 12, weight: .semibold))
                        Text(t("ספק ברירת מחדל", "Default Provider"))
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        isDefault ? accent.opacity(0.22) : Color.white.opacity(0.06),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().stroke(isDefault ? accent.opacity(0.7) : Color.white.opacity(0.12), lineWidth: 1)
                    )
                    .foregroundStyle(isDefault ? accent : .secondary)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                Button {
                    aiAuth.openLoginInTerminal(for: provider)
                } label: {
                    Label(
                        st.installed
                            ? (st.authenticated
                               ? t("החלף חשבון", "Re-auth")
                               : t("התחבר לחשבון", "Sign In"))
                            : t("התקן", "Install"),
                        systemImage: st.installed ? "person.crop.circle.badge.checkmark" : "arrow.down.circle"
                    )
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(st.authenticated ? .secondary : accent)
                .controlSize(.small)

                Button {
                    Task {
                        testingProvider = provider
                        let (ok, message) = await aiAuth.testConnection(for: provider)
                        testResults[provider] = (ok, message)
                        testingProvider = nil
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isTesting {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "bolt.horizontal.circle")
                        }
                        Text(t("בדוק חיבור", "Test"))
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isTesting || aiAuth.checking)

                Spacer()

                Text(provider.loginCommand)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary.opacity(0.8))
                    .environment(\.layoutDirection, .leftToRight)
            }

            if let result = testResults[provider] {
                HStack(spacing: 6) {
                    Image(systemName: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(result.ok ? .green : .orange)
                    Text(result.message)
                        .font(.caption)
                        .foregroundStyle(result.ok ? Color.green : Color.orange)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background((result.ok ? Color.green : Color.orange).opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 13)
                .fill(isDefault ? Color.white.opacity(0.07) : Color.white.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13)
                .stroke(isDefault ? accent.opacity(0.55) : Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private func providerStatusBadge(_ st: AIAuthManager.ProviderStatus) -> String {
        if st.authenticated { return t("מחובר", "Connected") }
        if st.installed { return t("נדרשת התחברות", "Sign in required") }
        return t("לא מותקן", "Not installed")
    }

    // MARK: - Tab 2: Studio Audio & SFX

    private var audioTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsCard(
                title: t("שרשרת מאסטרינג מקומית", "Local Mastering Stack"),
                subtitle: "Spotify Pedalboard + NoiseReduce + 2-Pass EBU R128 -16 LUFS"
            ) {
                VStack(spacing: 8) {
                    stackRow(
                        name: "Spotify Pedalboard",
                        detail: t("שרשרת שידור: HPF, EQ, דחיסה ולימיטר אמיתי", "Broadcast vocal chain: HPF, surgical EQ, compressor & limiter"),
                        ok: modelInfo.pedalboardAvailable
                    )
                    stackRow(
                        name: "NoiseReduce",
                        detail: t("סינון רעשי רקע אדפטיבי", "Adaptive spectral vocal noise reduction"),
                        ok: modelInfo.noiseReduceAvailable
                    )
                    stackRow(
                        name: "FFmpeg (2-Pass EBU R128 -16 LUFS)",
                        detail: t("נרמול עוצמת שידור מדויק דו-שלבי", "Two-pass broadcast loudness normalization (-16 LUFS)"),
                        ok: modelInfo.ffmpegAvailable
                    )
                    stackRow(
                        name: "DeepFilterNet",
                        detail: t("סינון עצבי מתקדם (אופציונלי, חלופה אוטומטית פעילה)", "Neural denoising (optional; studio fallback active)"),
                        ok: modelInfo.deepFilterNetAvailable,
                        optionalWhenMissing: true
                    )
                    stackRow(
                        name: "Python venv (~/.studiorec/venv)",
                        detail: modelInfo.venvPath,
                        ok: modelInfo.venvExists
                    )
                }
            }

            settingsCard(
                title: t("ברירות מחדל לעריכה ולייצוא", "Editing & Export Defaults"),
                subtitle: t("נשמר אוטומטית בהעדפות StudioRec", "Persisted automatically across StudioRec sessions")
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(isOn: $defaultStudioAudio) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t("סאונד אולפן כברירת מחדל", "Default Studio Audio Mastering"))
                                .font(.callout.weight(.medium))
                            Text(t("החל עיבוד Pedalboard + ניקוי רעשים + -16 LUFS אוטומטית",
                                   "Automatically run Pedalboard + noise reduction + -16 LUFS mastering"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Divider().overlay(Color.white.opacity(0.06))

                    Toggle(isOn: $defaultSFXEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t("אפקטים קוליים (SFX) כברירת מחדל", "Default Procedural SFX Pack"))
                                .font(.callout.weight(.medium))
                            Text(t("הוסף אפקטי מעבר, פופ לכתוביות והדגשות בעריכה",
                                   "Enable whooshes, callout pops & chapter chimes in renders"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Divider().overlay(Color.white.opacity(0.06))

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t("קצב פריימים ברירת מחדל", "Default Frame Rate"))
                                .font(.callout.weight(.medium))
                            Text(t("60 FPS חלק יותר להדגמות מסך, 30 FPS קומפקטי ומהיר",
                                   "60 FPS for ultra-smooth UI demos, 30 FPS for smaller files"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("", selection: $defaultFPS) {
                            Text("30 FPS").tag(30)
                            Text("60 FPS").tag(60)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 170)
                    }
                }
            }

            settingsCard(
                title: t("בידוד קול של macOS (Apple Voice Isolation)", "macOS Apple Voice Isolation"),
                subtitle: t("סינון רעשי רקע ברמת מערכת ההפעלה בזמן אמת", "Hardware-accelerated system microphone noise isolation")
            ) {
                HStack {
                    Text(t("פתח את בקר מצבי המיקרופון של אפל ובחר Voice Isolation לאיכות שידור מקסימלית.",
                           "Open Apple's microphone mode panel and choose Voice Isolation for clean live voice capture."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
                    } label: {
                        Label(t("פתח Voice Isolation", "Open Voice Isolation"), systemImage: "person.wave.2.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.26, green: 0.80, blue: 0.62))
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Tab 3: Captions & Models

    private var captionsTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsCard(
                title: t("מודלים מקומיים לתמלול (Whisper)", "Local Transcription Models"),
                subtitle: t("רצים מקומית על המעבד הגרפי של ה-Mac בלי לשלוח אודיו לענן", "Runs locally on Apple Silicon / CPU — no audio leaves your Mac")
            ) {
                VStack(spacing: 10) {
                    modelRow(
                        title: "ivrit.ai Whisper Large v3 Turbo",
                        subtitle: t("עברית מדויקת — מודל ivrit.ai ייעודי", "High-accuracy Hebrew — ivrit.ai fine-tuned model"),
                        model: modelInfo.ivritModel
                    )

                    modelRow(
                        title: "OpenAI Whisper Large v3 Turbo",
                        subtitle: t("אנגלית ורב-לשוני", "English & multilingual transcription"),
                        model: modelInfo.englishWhisperModel
                    )

                    stackRow(
                        name: "whisper-cli",
                        detail: t("מנוע הריצה המקומי של whisper.cpp", "Local whisper.cpp inference binary (~/.studiorec/bin/whisper-cli)"),
                        ok: modelInfo.whisperCliAvailable
                    )
                }
            }

            settingsCard(
                title: t("ברירות מחדל לכתוביות ושפה", "Default Language & Caption Style"),
                subtitle: t("יוחל בהקלטות ועריכות חדשות", "Used as default for new transcription & render jobs")
            ) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t("שפת דיבור ברירת מחדל", "Default Spoken Language"))
                                .font(.callout.weight(.medium))
                            Text(t("קובע באיזה מודל Whisper להשתמש כברירת מחדל", "Selects which Whisper model runs by default"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("", selection: $defaultSpokenLang) {
                            Text("עברית (ivrit.ai)").tag("he")
                            Text("English (Whisper)").tag("en")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 260)
                    }

                    Divider().overlay(Color.white.opacity(0.06))

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(t("סגנון כתוביות ברירת מחדל", "Default Caption Style"))
                                    .font(.callout.weight(.medium))
                                Text(t("בחר עיצוב כתוביות לייצוא הראשי ולרילס", "Choose caption visual preset for main exports & reels"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Picker("", selection: $defaultCaptionStyle) {
                                Text(t("גרפיטי", "Graffiti")).tag("graffiti")
                                Text(t("קופסה", "Box")).tag("box")
                                Text(t("נקי", "Clean")).tag("clean")
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 240)
                        }

                        captionStylePreview
                    }
                }
            }
        }
    }

    private var captionStylePreview: some View {
        let sample = isEn ? "Studio quality, 100% local." : "איכות אולפן, 100% מקומי."
        return HStack {
            Spacer()
            Group {
                switch defaultCaptionStyle {
                case "graffiti":
                    Text(sample)
                        .font(.system(size: 14, weight: .black, design: .rounded))
                        .foregroundStyle(.yellow)
                        .shadow(color: .black, radius: 1, x: 1.5, y: 1.5)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                case "box":
                    Text(sample)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 7))
                default:
                    Text(sample)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.85), radius: 3)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                }
            }
            Spacer()
        }
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.06)))
    }

    // MARK: - Tab 4: Recording & General

    private var generalTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsCard(
                title: t("שפת הממשק", "Interface Language"),
                subtitle: t("משנה מיידית את כיוון הממשק (RTL / LTR) ואת כל התוויות", "Immediately switches UI direction (RTL / LTR) and labels")
            ) {
                HStack {
                    Text(t("שפת StudioRec", "StudioRec Language"))
                        .font(.callout.weight(.medium))
                    Spacer()
                    Picker("", selection: $uiLang) {
                        Text("עברית").tag("he")
                        Text("English").tag("en")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 190)
                }
            }

            settingsCard(
                title: t("תיקיית ההקלטות", "Recordings Folder"),
                subtitle: t("כל הסשנים, קבצי האודיו והסרטונים המיוצאים נשמרים כאן", "All recorded sessions, clean audio tracks & exports live here")
            ) {
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill")
                        .font(.title3)
                        .foregroundStyle(.blue)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("~/Movies/StudioRec")
                            .font(.callout.weight(.semibold))
                        Text(Recorder.rootDir.path)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .environment(\.layoutDirection, .leftToRight)
                            .textSelection(.enabled)
                    }

                    Spacer()

                    Button {
                        let dir = Recorder.rootDir
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(dir)
                    } label: {
                        Label(t("פתח בפיינדר", "Open in Finder"), systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            settingsCard(
                title: t("פרטיות והסתרה בהקלטת מסך", "Invisible Floating Panels"),
                subtitle: t("הגנה מובנית ברמת חלון ו-ScreenCaptureKit", "Built-in window & ScreenCaptureKit capture exclusion")
            ) {
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.mint.opacity(0.16))
                            .frame(width: 38, height: 38)
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.mint)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(t("הפאנל הצף (HUD) ובועת המצלמה מוסתרים מהקלטת המסך",
                               "Floating HUD & Camera Bubble NEVER appear in screen recordings"))
                            .font(.callout.weight(.semibold))
                        Text(t("שני החלונות מוגדרים עם sharingType = .none וגם מוחרגים דרך SCContentFilter (excludingApplications), כך שהטלפרומפטר, הערות הדיבור, בקרי הרקע ובועת המצלמה גלויים רק לך בזמן ההקלטה.",
                               "Both floating windows use macOS sharingType = .none combined with ScreenCaptureKit SCContentFilter exclusion, ensuring your teleprompter, quick talking points, background switcher, and camera bubble remain 100% invisible to the recorded video."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: - Reusable Setting Components

    private func settingsCard<Content: View>(
        title: String,
        subtitle: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(Color.white.opacity(0.08), lineWidth: 1))
    }

    private func stackRow(name: String, detail: String, ok: Bool, optionalWhenMissing: Bool = false) -> some View {
        let dotColor: Color = ok ? .green : (optionalWhenMissing ? .secondary : .orange)
        let badgeText: String = ok
            ? t("זמין", "Ready")
            : (optionalWhenMissing ? t("אופציונלי", "Optional") : t("חסר", "Missing"))

        return HStack(spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : (optionalWhenMissing ? "circle.dashed" : "exclamationmark.triangle.fill"))
                .font(.caption)
                .foregroundStyle(dotColor)

            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.callout.weight(.medium))
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            Text(badgeText)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(dotColor.opacity(0.15), in: Capsule())
                .foregroundStyle(dotColor)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 9))
    }

    private func modelRow(title: String, subtitle: String, model: ModelCheckInfo.LocalModelStatus) -> some View {
        let color: Color = model.exists ? .green : .orange
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9)
                    .fill(color.opacity(0.14))
                    .frame(width: 34, height: 34)
                Image(systemName: model.exists ? "checkmark.seal.fill" : "exclamationmark.circle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(color)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.callout.weight(.semibold))
                    Text(model.filename)
                        .font(.system(size: 10, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.08), in: Capsule())
                        .foregroundStyle(.secondary)
                }
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(model.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .environment(\.layoutDirection, .leftToRight)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 3) {
                Text(model.exists ? t("מותקן", "Installed") : t("חסר", "Missing"))
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(color.opacity(0.16), in: Capsule())
                    .foregroundStyle(color)

                if model.exists {
                    Text(model.formattedSize)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.06)))
    }

    private func refreshEnvironmentInfo() async {
        guard !checkingModels else { return }
        checkingModels = true
        defer { checkingModels = false }
        let inspected = await Task.detached(priority: .userInitiated) {
            ModelCheckInfo.inspect()
        }.value
        modelInfo = inspected
    }
}

// MARK: - 4-Provider Auth Sheet (Wraps T3-style StudioSettingsView on Providers tab)

struct AIAuthSheet: View {
    @EnvironmentObject var aiAuth: AIAuthManager
    var initialTab: StudioSettingsTab = .providers

    var body: some View {
        StudioSettingsView(initialTab: initialTab, isSheet: true)
            .environmentObject(aiAuth)
    }
}
