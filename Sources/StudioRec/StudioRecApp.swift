import SwiftUI
import AppKit

@main
struct StudioRecApp: App {
    @StateObject private var recorder = Recorder()
    @StateObject private var library = Library()
    @StateObject private var engine = EngineRunner()

    var body: some Scene {
        Window("StudioRec", id: "main") {
            ContentView()
                .environmentObject(recorder)
                .environmentObject(library)
                .environmentObject(engine)
                .environment(\.layoutDirection, .rightToLeft)
                .preferredColorScheme(.dark)
                .tint(.red)
                .frame(minWidth: 1180, minHeight: 700)
        }
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra {
            MenuContent().environmentObject(recorder)
        } label: {
            Image(systemName: recorder.isRecording ? "record.circle.fill" : "record.circle")
        }
    }
}

struct MenuContent: View {
    @EnvironmentObject var recorder: Recorder
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(recorder.isRecording ? "עצור הקלטה  \(timeString(recorder.elapsed))" : "התחל הקלטה") {
            Task {
                if recorder.isRecording { await recorder.stop() } else { await recorder.start() }
            }
        }
        Button("פתח את StudioRec") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button("יציאה") { NSApp.terminate(nil) }
    }
}

struct ContentView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var recorder: Recorder
    @EnvironmentObject var engine: EngineRunner
    @State private var selection: String? = "record"

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label("הקלטה חדשה", systemImage: "record.circle").tag("record")
                Section("הקלטות") {
                    ForEach(library.sessions) { s in
                        Label(s.title, systemImage: s.has("final.mp4") ? "checkmark.seal.fill" : "film")
                            .tag(s.id)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
            .safeAreaInset(edge: .bottom) {
                if !engine.isInstalled {
                    Text("מנוע העיבוד לא מותקן. הרץ install.sh")
                        .font(.caption)
                        .padding(8)
                        .frame(maxWidth: .infinity)
                        .background(.orange.opacity(0.25))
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
    }
}
