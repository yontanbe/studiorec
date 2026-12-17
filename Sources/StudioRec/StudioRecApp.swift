import SwiftUI
import AppKit

@main
struct StudioRecApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var lifecycle
    @StateObject private var recorder = Recorder()
    @StateObject private var library = Library()
    @StateObject private var engine = EngineRunner()
    @StateObject private var mic = MicMonitor()
    @StateObject private var aiAuth = AIAuthManager()

    var body: some Scene {
        Window("StudioRec", id: "main") {
            ContentView()
                .environmentObject(recorder)
                .environmentObject(library)
                .environmentObject(engine)
                .environmentObject(mic)
                .environmentObject(aiAuth)
                .uiLanguage()
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .frame(minWidth: 1100, minHeight: 700)
                .onAppear { DebugSnapshot.runIfRequested(recorder: recorder, library: library) }
                .onAppear {
                    recorder.mic = mic
#if SOAK
                    SoakRunner.start(recorder: recorder)
#endif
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
                .uiLanguage()
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }

        MenuBarExtra {
            MenuContent()
                .environmentObject(recorder)
                .environmentObject(aiAuth)
        } label: {
            HStack(spacing: 4) {
                Image(nsImage: MenuBarIcon.image(isRecording: recorder.isRecording, isPaused: recorder.isPaused))
                if recorder.isRecording {
                    Text(L.ltr(timeString(recorder.elapsed)))
                        .font(.caption.monospacedDigit())
                }
            }
            .ltrIsland()
        }
    }
}

/// אייקון שורת התפריטים: סמל SF חד (נקודות vector) כ-template במצב רגיל
/// (מתהפך אוטומטית בין מצב בהיר/כהה), וצבעוני (אדום/כתום) בזמן הקלטה/השהיה.
enum MenuBarIcon {
    @MainActor
    static func image(isRecording: Bool, isPaused: Bool) -> NSImage {
        let name = isRecording ? (isPaused ? "pause.circle.fill" : "record.circle.fill") : "record.circle"
        var config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular, scale: .medium)
        if isRecording {
            config = config.applying(.init(paletteColors: [isPaused ? .systemOrange : .systemRed]))
        }
        let base = NSImage(systemSymbolName: name, accessibilityDescription: "StudioRec")
        let image = base?.withSymbolConfiguration(config) ?? NSImage(size: NSSize(width: 18, height: 18))
        image.isTemplate = !isRecording
        return image
    }
}

struct MenuContent: View {
    @EnvironmentObject var recorder: Recorder
    @EnvironmentObject var aiAuth: AIAuthManager
    @Environment(\.openWindow) private var openWindow
    // התלות ב-uiLang גורמת לתפריט להתרנדר מחדש כשהשפה משתנה.
    @AppStorage(L.key) private var uiLang = "he"

    var body: some View {
        if recorder.isRecording {
            Text(recorder.isPaused ? "⏸ \(L.ltr(timeString(recorder.elapsed)))" : "● REC \(L.ltr(timeString(recorder.elapsed)))")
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

/// What the main window shows during a recording. The full record screen is expensive to lay out, and keeping it alive
/// behind the recording is what starved the Stop button, so it is not on screen at all until the recording ends.
private struct RecordingInProgressView: View {
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            SRRecIndicator(isPaused: recorder.isPaused, timeText: timeString(recorder.elapsed))
            if let warning = recorder.captureWarning {
                Text(warning).font(Theme.Typo.body).foregroundStyle(Theme.warning)
            }
            HStack(spacing: Theme.Space.sm) {
                Button { Task { await recorder.togglePause() } } label: {
                    Label(recorder.isPaused ? tr("המשך", "Resume") : tr("השהה", "Pause"),
                          systemImage: recorder.isPaused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.srSecondary)
                .disabled(recorder.transitioning)
                Button { Task { await recorder.stop() } } label: {
                    Label(tr("עצור", "Stop"), systemImage: "stop.fill")
                }
                .buttonStyle(.srDestructive)
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            Text(tr("ההקלטה נשמרת לדיסק כל הזמן.", "The recording is saved to disk all the time."))
                .font(Theme.Typo.caption)
                .foregroundStyle(Theme.textTertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ContentView: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var recorder: Recorder
    @EnvironmentObject var engine: EngineRunner
    @EnvironmentObject var aiAuth: AIAuthManager
    @AppStorage(L.key) private var uiLang = "he"
    @State private var selection: String? = "record"
    /// The last finished recording this window has already switched to.
    @State private var openedRecording: String?
    @State private var showAIAuth = false
    @FocusState private var sidebarFocused: Bool

    /// Only the long-recording test turns this on, to measure what the old arrangement cost.
    private var keepsRecordScreen: Bool {
#if SOAK
        SoakFaults.oldBehaviour
#else
        false
#endif
    }

    /// Arrow-key navigation: moves selection through "New recording" and the visible recordings.
    private func moveSelection(_ delta: Int) {
        let ids = ["record"] + library.visibleSessions.map(\.id)
        let cur = ids.firstIndex(of: selection ?? "record") ?? 0
        let next = min(max(cur + delta, 0), ids.count - 1)
        guard next != cur || !ids.contains(selection ?? "") else { return }
        withAnimation(Theme.Motion.snappy) { selection = ids[next] }
    }

    /// הבורר לא כותב ישירות בזמן שה-Picker עדיין מטפל באירוע: הכתיבה נדחית לסיבוב הבא של
    /// ה-run loop וללא אנימציה, כדי שהחלפת שפה לא תבנה מחדש את ה-hierarchy תוך כדי עדכון.
    private var languageSelection: Binding<String> {
        Binding(
            get: { uiLang == "en" ? "en" : "he" },
            set: { new in
                guard new != uiLang else { return }
                DispatchQueue.main.async {
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) { uiLang = new }
                }
            }
        )
    }

    /// Sidebar row button: sets the same `selection` state the old List did (spring-animated).
    private func sidebarButton<Content: View>(tag: String, @ViewBuilder _ content: () -> Content) -> some View {
        Button {
            withAnimation(Theme.Motion.snappy) { selection = tag }
            sidebarFocused = true
        } label: {
            content()
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        // A plain HStack instead of NavigationSplitView: under a right-to-left layout on macOS 26 the split
        // view's sidebar column keeps an invisible hit area on the physical left edge, which swallowed every
        // click on the left ~240pt of the record screen (camera, mic, display pickers). HStack mirrors cleanly.
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    sidebarButton(tag: "record") {
                        SRSidebarRow(icon: "record.circle", title: tr("הקלטה חדשה", "New recording"),
                                     isSelected: selection == "record",
                                     iconTint: selection == "record" ? Theme.record : nil)
                    }

                    ProjectSwitcher(library: library)
                        .padding(.vertical, Theme.Space.xs)

                    SRSidebarSection(tr("הקלטות", "Recordings"), count: library.visibleSessions.isEmpty ? nil : library.visibleSessions.count)

                    if library.visibleSessions.isEmpty {
                        VStack(spacing: Theme.Space.sm) {
                            Image(systemName: "film.stack")
                                .font(.system(size: 20, weight: .regular))
                                .foregroundStyle(Theme.textTertiary)
                            Text(tr("אין הקלטות עדיין", "No recordings yet"))
                                .font(Theme.Typo.subheading)
                                .foregroundStyle(Theme.textSecondary)
                            Text(tr("ההקלטות שלך יופיעו כאן אחרי ההקלטה הראשונה.", "Your recordings will appear here after your first take."))
                                .font(Theme.Typo.caption)
                                .foregroundStyle(Theme.textTertiary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, Theme.Space.xl)
                    } else {
                        ForEach(library.visibleSessions) { s in
                            sidebarButton(tag: s.id) {
                                SRSidebarRow(icon: library.exported.contains(s.id) ? "checkmark.seal.fill" : "film",
                                             title: s.title,
                                             isSelected: selection == s.id,
                                             iconTint: library.exported.contains(s.id) ? Theme.success : nil)
                            }
                            .contextMenu {
                                MoveToProjectMenu(session: s)
                                Divider()
                                SessionActionItems(session: s)
                            }
                        }
                    }
                }
                .padding(.horizontal, Theme.Space.sm)
                .padding(.top, 36)  // clears the traffic lights (hidden title bar)
                .padding(.bottom, Theme.Space.md)
            }
            .ignoresSafeArea(.container, edges: .top)
            .focusable()
            .focusEffectDisabled()
            .focused($sidebarFocused)
            .onKeyPress(.upArrow) { moveSelection(-1); return .handled }
            .onKeyPress(.downArrow) { moveSelection(1); return .handled }
            .background(Theme.canvasDeep)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: Theme.Space.sm) {
                    if !engine.isInstalled {
                        Text(tr("מנוע העיבוד לא מותקן. הרץ install.sh", "Engine not installed. Run install.sh"))
                            .font(Theme.Typo.caption)
                            .foregroundStyle(Theme.warning)
                            .multilineTextAlignment(.leading)
                            .padding(Theme.Space.sm)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous).strokeBorder(Theme.warning.opacity(0.3), lineWidth: 0.5))
                            .padding(.horizontal, Theme.Space.sm)
                    }

                    // AI accounts + settings dock
                    VStack(spacing: 0) {
                        Button {
                            showAIAuth = true
                        } label: {
                            HStack(spacing: Theme.Space.sm) {
                                SRStatusDot(tone: aiAuth.connectedCount > 0 ? .success : .warning, size: 7)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(tr("\(aiAuth.connectedCount)/4 AI מחוברים", "\(aiAuth.connectedCount)/4 AI connected"))
                                        .font(Theme.Typo.subheading)
                                        .foregroundStyle(Theme.textPrimary)
                                        .lineLimit(1)
                                    Text(aiAuth.selectedProvider.displayName)
                                        .font(Theme.Typo.caption)
                                        .foregroundStyle(Theme.textSecondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                HStack(spacing: 3) {
                                    ForEach(AIProviderKind.allCases) { p in
                                        let st = aiAuth.status(for: p)
                                        SRStatusDot(tone: st.authenticated ? .success : (st.installed ? .warning : .neutral), size: 5)
                                    }
                                }
                            }
                            .padding(.horizontal, Theme.Space.md)
                            .padding(.vertical, Theme.Space.sm + 2)
                            .frame(maxWidth: .infinity)
                            .srHoverHighlight(radius: 0)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(tr("נהל חיבורים ל-Claude, Codex, Antigravity ו-Gemini", "Manage Claude, Codex, Antigravity & Gemini connections"))

                        SRDivider()

                        SettingsLink {
                            HStack(spacing: Theme.Space.sm) {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Theme.textSecondary)
                                Text(tr("הגדרות וחשבונות", "Settings"))
                                    .font(Theme.Typo.subheading)
                                    .foregroundStyle(Theme.textPrimary)
                                Spacer(minLength: 4)
                                SRKeycap("⌘,")
                            }
                            .padding(.horizontal, Theme.Space.md)
                            .padding(.vertical, Theme.Space.sm)
                            .frame(maxWidth: .infinity)
                            .srHoverHighlight(radius: 0)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(tr("פתח חלון הגדרות מלא (⌘,)", "Open StudioRec Settings (⌘,)"))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                    .srSurface(radius: Theme.Radius.md, style: .flat)
                    .padding(.horizontal, Theme.Space.sm)

                    Picker("", selection: languageSelection) {
                        Text("עברית").tag("he")
                        Text("English").tag("en")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding([.horizontal, .bottom], Theme.Space.sm)
                }
                .padding(.top, Theme.Space.sm)
                .background(Theme.canvasDeep)
                .overlay(alignment: .top) { SRDivider() }
            }
            .frame(width: 240)
            .frame(maxHeight: .infinity)

            Rectangle().fill(Theme.hairline).frame(width: 0.5)
                .ignoresSafeArea(.container, edges: .top)

            Group {
            // Until the new recording is selected, keep the light screen: otherwise the whole record screen is laid
            // out between Stop and the editor, only to be thrown away.
            if recorder.isRecording || recorder.lastSessionURL?.path != openedRecording, !keepsRecordScreen {
                RecordingInProgressView()
            } else if let sel = selection, sel != "record", let s = library.sessions.first(where: { $0.id == sel }) {
                // .id כולל את השפה: מסכי הפירוט אינם צופים ב-uiLang בעצמם, ולכן נבנים מחדש בהחלפה.
                // (ה-id לא על השורש, כדי שה-Picker וה-NavigationSplitView לא יושמדו תוך כדי האירוע.)
                EditorView(session: s).id("\(s.id)|\(uiLang)")
            } else {
                RecordView().id("record|\(uiLang)")
            }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(.container, edges: .top)
        }
        .onAppear {
            library.reload()
            openedRecording = recorder.lastSessionURL?.path
        }
        .onChange(of: recorder.lastSessionURL) { _, url in
            library.reload()
            if let url { selection = url.path }
            openedRecording = url?.path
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
