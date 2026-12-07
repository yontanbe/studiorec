import SwiftUI
import AppKit

@main
struct StudioRecApp: App {
    @StateObject private var recorder = Recorder()
    @State private var processing = false
    @State private var layout = "loom"
    @State private var language = "he"

    var body: some Scene {
        MenuBarExtra("StudioRec", systemImage: recorder.isRecording ? "record.circle.fill" : "record.circle") {
            VStack(alignment: .leading, spacing: 8) {
                Text(recorder.status).font(.headline)

                Button(recorder.isRecording ? "עצור הקלטה" : "התחל הקלטה") {
                    Task {
                        if recorder.isRecording { await recorder.stop() }
                        else {
                            await recorder.requestPermissions()
                            await recorder.start()
                        }
                    }
                }

                Toggle("מצלמה", isOn: $recorder.recordCamera)
                Toggle("סאונד מערכת", isOn: $recorder.recordSystemAudio)

                Divider()
                Picker("פריסה", selection: $layout) {
                    Text("בועת מצלמה (לום)").tag("loom")
                    Text("פודקאסט").tag("podcast")
                    Text("מפוצל").tag("split")
                }
                Picker("שפה", selection: $language) {
                    Text("עברית").tag("he")
                    Text("English").tag("en")
                }

                Button(processing ? "מעבד" : "עבד את ההקלטה האחרונה") {
                    guard let dir = recorder.lastSessionURL else { return }
                    processing = true
                    Task.detached {
                        Engine.run(session: dir, layout: layout, language: language)
                        await MainActor.run { processing = false }
                    }
                }
                .disabled(recorder.lastSessionURL == nil || processing)

                Button("פתח תיקיית הקלטות") {
                    let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
                    NSWorkspace.shared.open(movies.appendingPathComponent("StudioRec"))
                }
                Divider()
                Button("יציאה") { NSApplication.shared.terminate(nil) }
            }
            .padding(12)
            .frame(width: 260)
        }
        .menuBarExtraStyle(.window)
    }
}

enum Engine {
    /// מריץ את מנוע הפייתון על תיקיית ההקלטה.
    static func run(session: URL, layout: String, language: String) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let root = home.appendingPathComponent(".studiorec")
        let py = root.appendingPathComponent("venv/bin/python3")
        let script = root.appendingPathComponent("engine/studiorec_engine.py")
        let p = Process()
        p.executableURL = py
        p.arguments = [script.path, "all", session.path, "--layout", layout, "--lang", language]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "")
        p.environment = env
        try? p.run()
        p.waitUntilExit()
    }
}
