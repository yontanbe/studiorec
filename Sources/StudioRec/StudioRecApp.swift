import SwiftUI
import AppKit

@main
struct StudioRecApp: App {
    @StateObject private var recorder = Recorder()
    @StateObject private var library = Library()
    @StateObject private var engine = EngineRunner()
    @StateObject private var mic = MicMonitor()
    @AppStorage("uiLang") private var uiLang = "he"

    var body: some Scene {
        Window("StudioRec", id: "main") {
            ContentView()
                .environmentObject(recorder)
                .environmentObject(library)
                .environmentObject(engine)
                .environmentObject(mic)
                .environment(\.layoutDirection, uiLang == "en" ? .leftToRight : .rightToLeft)
                .preferredColorScheme(.dark)
                .tint(.red)
                .frame(minWidth: 1280, minHeight: 760)
                .id(uiLang)
                .onAppear { recorder.mic = mic }
        }
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra {
            MenuContent().environmentObject(recorder)
        } label: {
            Image(systemName: recorder.isRecording ? (recorder.isPaused ? "pause.circle.fill" : "record.circle.fill") : "record.circle")
        }
    }
}

struct MenuContent: View {
    @EnvironmentObject var recorder: Recorder
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if recorder.isRecording {
            Text("● \(timeString(recorder.elapsed))")
            Button(recorder.isPaused ? tr("המשך הקלטה", "Resume") : tr("השהה הקלטה", "Pause")) {
                Task { await recorder.togglePause() }
            }
            Button(tr("עצור הקלטה", "Stop recording")) { Task { await recorder.stop() } }
        } else {
            Button(tr("התחל הקלטה", "Start recording")) { Task { await recorder.start() } }
        }
        Button(tr("פתח את StudioRec", "Open StudioRec")) {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button(tr("יציאה", "Quit")) { NSApp.terminate(nil) }
    }
}

struct ContentView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var recorder: Recorder
    @EnvironmentObject var engine: EngineRunner
    @AppStorage("uiLang") private var uiLang = "he"
    @State private var selection: String? = "record"

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label(tr("הקלטה חדשה", "New recording"), systemImage: "record.circle").tag("record")
                Section(tr("הקלטות", "Recordings")) {
                    ForEach(library.sessions) { s in
                        Label(s.title, systemImage: s.has("final.mp4") ? "checkmark.seal.fill" : "film")
                            .tag(s.id)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 6) {
                    if !engine.isInstalled {
                        Text(tr("מנוע העיבוד לא מותקן. הרץ install.sh", "Engine not installed. Run install.sh"))
                            .font(.caption)
                            .padding(8)
                            .frame(maxWidth: .infinity)
                            .background(.orange.opacity(0.25))
                    }
                    Picker("", selection: $uiLang) {
                        Text("עברית").tag("he")
                        Text("English").tag("en")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(8)
                }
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
    }
}
