import SwiftUI
import AppKit

#if DEBUG
/// DEBUG-only visual QA hook. Set STUDIOREC_SNAPSHOT_DIR=<dir> and launch the debug binary
/// (optionally with `-uiLang en` / `-uiLang he` as arguments, which override defaults without persisting).
/// A few seconds after launch it renders the main window and a few synthetic screens to PNGs, then quits.
enum DebugSnapshot {
    @MainActor private static var started = false

    @MainActor
    static func runIfRequested(recorder: Recorder, library: Library) {
        guard let dir = ProcessInfo.processInfo.environment["STUDIOREC_SNAPSHOT_DIR"], !started else { return }
        started = true
        Task { @MainActor in
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            let lang = L.isEnglish ? "en" : "he"

            // 0. Fake data in the live app: two recordings in the sidebar, camera background in blur mode.
            let fakeA = makeFakeSession(in: dir, lang: lang, suffix: "a", title: lang == "en" ? "Launch podcast" : "פודקאסט השקה")
            let fakeB = makeFakeSession(in: dir, lang: lang, suffix: "b", title: lang == "en" ? "Weekly slides" : "מצגת שבועית")
            let prevProject = ProjectStore.shared.currentID
            ProjectStore.shared.select(ProjectStore.allID)
            library.sessions = [fakeA, fakeB]
            recorder.recordCamera = true
            recorder.updateLiveBackground(BackgroundConfig(mode: .blur, blurStrength: 0.6, edge: .normal))
            try? await Task.sleep(nanoseconds: 500_000_000)

            // 1. The real main window at the minimum and a comfortable size.
            if let win = NSApp.windows.filter({ $0.isVisible && $0.styleMask.contains(.titled) })
                .max(by: { $0.frame.width < $1.frame.width }) {
                for size in [CGSize(width: 1100, height: 700), CGSize(width: 1440, height: 900)] {
                    win.setContentSize(size)
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    let tag = "\(Int(size.width))x\(Int(size.height))"
                    if let content = win.contentView {
                        capture(view: content, to: "\(dir)/record-\(lang)-\(tag).png")
                    }
                }
            }

            ProjectStore.shared.select(prevProject)
            // 1b. Whole record screen (tall, so nothing is below the fold) with the gallery row visible.
            let tallRecorder = Recorder()
            tallRecorder.recordCamera = true
            tallRecorder.updateLiveBackground(BackgroundConfig(mode: .image, imagePath: BackgroundCatalog.bundled().first?.url.path, edge: .soft))
            let tallLib = Library()
            await render(RecordView().environmentObject(tallRecorder).environmentObject(AIAuthManager()).environmentObject(MicMonitor())
                            .uiLanguage().preferredColorScheme(.dark).tint(Theme.accent),
                         size: CGSize(width: 1100, height: 1500), name: "record-full-\(lang)", wait: 3_000_000_000, dir: dir)
            _ = tallLib

            // 2. Synthetic screens (own windows, own env objects).
            let aiAuth = AIAuthManager()
            let engine = EngineRunner()
            let session = makeFakeSession(in: dir, lang: lang)

            await render(EditorView(session: session)
                            .environmentObject(engine).environmentObject(aiAuth)
                            .uiLanguage().tint(Theme.accent),
                         size: CGSize(width: 1280, height: 800), name: "editor-\(lang)", wait: 3_000_000_000, dir: dir)

            await render(StudioSettingsView(initialTab: .providers, isSheet: true)
                            .environmentObject(aiAuth).uiLanguage().tint(Theme.accent),
                         size: CGSize(width: 860, height: 620), name: "settings-\(lang)", wait: 2_000_000_000, dir: dir)

            await render(StudioSettingsView(initialTab: .audio, isSheet: true)
                            .environmentObject(aiAuth).uiLanguage().tint(Theme.accent),
                         size: CGSize(width: 860, height: 620), name: "settings-audio-\(lang)", wait: 2_000_000_000, dir: dir)

            NSApp.terminate(nil)
        }
    }

    @MainActor
    private static func makeFakeSession(in dir: String, lang: String, suffix: String = "", title: String? = nil) -> RecSession {
        let url = URL(fileURLWithPath: dir).appendingPathComponent("fake/2026-01-\(suffix.isEmpty ? "01" : (suffix == "a" ? "02" : "03"))_10-00-00\(suffix.isEmpty ? "-\(lang)" : "")", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for f in ["screen.mov", "camera.mov", "mic.wav"] {
            FileManager.default.createFile(atPath: url.appendingPathComponent(f).path, contents: Data())
        }
        let texts = lang == "en"
            ? ["Welcome to the show, today we talk about design.", "First, why calm interfaces win.", "Second, hairlines instead of shadows.", "Finally, a single accent color.", "Thanks for watching."]
            : ["ברוכים הבאים לתוכנית, היום נדבר על עיצוב.", "קודם כל, למה ממשקים רגועים מנצחים.", "שנית, קווים דקים במקום צללים.", "לבסוף, צבע הדגשה אחד.", "תודה שצפיתם."]
        let segs = texts.enumerated().map { Segment(start: Double($0.offset) * 6, end: Double($0.offset) * 6 + 5.5, text: $0.element) }
        if let data = try? JSONEncoder().encode(segs) {
            try? data.write(to: url.appendingPathComponent("segments.json"))
        }
        return RecSession(url: url)
    }

    @MainActor
    private static func render<V: View>(_ view: V, size: CGSize, name: String, wait: UInt64, dir: String) async {
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        let win = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = host
        win.alphaValue = 0.01
        win.orderFront(nil)
        try? await Task.sleep(nanoseconds: wait)
        host.frame = CGRect(origin: .zero, size: size)
        capture(view: host, to: "\(dir)/\(name).png")
        win.orderOut(nil)
    }

    @MainActor
    private static func capture(view: NSView, to path: String) {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }
}
#else
enum DebugSnapshot {
    @MainActor static func runIfRequested(recorder: Recorder, library: Library) {}
}
#endif
