import SwiftUI
import AppKit

@main
struct StudioRecApp: App {
    @StateObject private var recorder = Recorder()
    @StateObject private var library = Library()
    @StateObject private var engine = EngineRunner()
    @StateObject private var mic = MicMonitor()
    @StateObject private var aiAuth = AIAuthManager()
    @AppStorage("uiLang") private var uiLang = "he"

    var body: some Scene {
        Window("StudioRec", id: "main") {
            ContentView()
                .environmentObject(recorder)
                .environmentObject(library)
                .environmentObject(engine)
                .environmentObject(mic)
                .environmentObject(aiAuth)
                .environment(\.layoutDirection, uiLang == "en" ? .leftToRight : .rightToLeft)
                .preferredColorScheme(.dark)
                .tint(.red)
                .frame(minWidth: 1280, minHeight: 760)
                .id(uiLang)
                .onAppear {
                    recorder.mic = mic
                }
                .task {
                    recorder.mic = mic
                    await aiAuth.refreshAll()
                }
        }
        .windowStyle(.hiddenTitleBar)

        Settings {
            StudioSettingsView()
                .environmentObject(aiAuth)
                .environment(\.layoutDirection, uiLang == "en" ? .leftToRight : .rightToLeft)
                .preferredColorScheme(.dark)
                .tint(.red)
        }

        MenuBarExtra {
            MenuContent()
                .environmentObject(recorder)
                .environmentObject(aiAuth)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: recorder.isRecording
                      ? (recorder.isPaused ? "pause.circle.fill" : "record.circle.fill")
                      : "record.circle")
                    .foregroundStyle(recorder.isRecording ? (recorder.isPaused ? Color.orange : Color.red) : Color.primary)
                if recorder.isRecording {
                    Text(timeString(recorder.elapsed))
                        .font(.caption.monospacedDigit())
                }
            }
        }
    }
}

struct MenuContent: View {
    @EnvironmentObject var recorder: Recorder
    @EnvironmentObject var aiAuth: AIAuthManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if recorder.isRecording {
            Text(recorder.isPaused ? "⏸ \(timeString(recorder.elapsed))" : "● REC \(timeString(recorder.elapsed))")
            Button(recorder.isPaused ? tr("המשך הקלטה", "Resume") : tr("השהה הקלטה", "Pause")) {
                Task { await recorder.togglePause() }
            }
            Button(tr("עצור הקלטה", "Stop recording")) { Task { await recorder.stop() } }
        } else {
            Button(tr("התחל הקלטה", "Start recording")) { Task { await recorder.start() } }
        }
        Divider()
        Button(tr("פתח את StudioRec", "Open StudioRec")) {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        SettingsLink {
            Label(tr("הגדרות וחשבונות...", "Settings & Accounts..."), systemImage: "gearshape")
        }
        Divider()
        Button(tr("יציאה", "Quit")) { NSApp.terminate(nil) }
    }
}

struct ContentView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var recorder: Recorder
    @EnvironmentObject var engine: EngineRunner
    @EnvironmentObject var aiAuth: AIAuthManager
    @AppStorage("uiLang") private var uiLang = "he"
    @State private var selection: String? = "record"
    @State private var showAIAuth = false

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label(tr("הקלטה חדשה", "New recording"), systemImage: "record.circle")
                    .tag("record")
                Section(tr("הקלטות", "Recordings")) {
                    ForEach(library.sessions) { s in
                        Label(s.title, systemImage: s.has("final.mp4") ? "checkmark.seal.fill" : "film")
                            .tag(s.id)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 240)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    if !engine.isInstalled {
                        Text(tr("מנוע העיבוד לא מותקן. הרץ install.sh", "Engine not installed. Run install.sh"))
                            .font(.caption)
                            .padding(8)
                            .frame(maxWidth: .infinity)
                            .background(.orange.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                            .padding(.horizontal, 8)
                    }

                    // Integrated T3-style AI Accounts + Settings Dock
                    VStack(spacing: 0) {
                        Button {
                            showAIAuth = true
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(aiAuth.connectedCount > 0 ? Color.green : Color.orange)
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(tr("\(aiAuth.connectedCount)/4 AI מחוברים", "\(aiAuth.connectedCount)/4 AI connected"))
                                        .font(.caption.weight(.semibold))
                                    Text(aiAuth.selectedProvider.displayName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                HStack(spacing: 3) {
                                    ForEach(AIProviderKind.allCases) { p in
                                        let st = aiAuth.status(for: p)
                                        Circle()
                                            .fill(st.authenticated ? Color.green : (st.installed ? Color.orange : Color.gray.opacity(0.5)))
                                            .frame(width: 6, height: 6)
                                    }
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(tr("נהל חיבורים ל-Claude, Codex, Antigravity ו-Gemini", "Manage Claude, Codex, Antigravity & Gemini connections"))

                        Rectangle()
                            .fill(Color.white.opacity(0.08))
                            .frame(height: 1)

                        SettingsLink {
                            HStack(spacing: 7) {
                                Image(systemName: "gearshape.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Text(tr("הגדרות וחשבונות", "Settings"))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.88))
                                Spacer()
                                Text("⌘,")
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(tr("פתח חלון הגדרות מלא (⌘,)", "Open StudioRec Settings (⌘,)"))
                    }
                    .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 11))
                    .overlay(RoundedRectangle(cornerRadius: 11).stroke(.white.opacity(0.09)))
                    .padding(.horizontal, 8)

                    Picker("", selection: $uiLang) {
                        Text("עברית").tag("he")
                        Text("English").tag("en")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding([.horizontal, .bottom], 8)
                }
                .padding(.top, 4)
            }
        } detail: {
            if let sel = selection, sel != "record", let s = library.sessions.first(where: { $0.id == sel }) {
                EditorView(session: s).id(s.id)
            } else {
                RecordView()
            }
        }
        .onAppear { library.reload() }
        .onChange(of: recorder.lastSessionURL) { _, url in
            library.reload()
            if let url { selection = url.path }
        }
        .onChange(of: engine.running) { _, running in
            if !running { library.reload() }
        }
        .sheet(isPresented: $showAIAuth) {
            AIAuthSheet()
                .environmentObject(aiAuth)
        }
    }
}
