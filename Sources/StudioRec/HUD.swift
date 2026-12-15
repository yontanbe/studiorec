import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class RecordingHUDPanel {
    private var panel: NSPanel?

    func show(recorder: Recorder, mic: MicMonitor?) {
        hide()
        let width: CGFloat = 680
        let rect = CGRect(x: 0, y: 0, width: width, height: 86)
        let panel = HUDWindow(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = true
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let root = RecordingHUD(recorder: recorder, mic: mic ?? MicMonitor())
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: HUDHeight.self, value: geometry.size.height)
                }
            }
            .onPreferenceChange(HUDHeight.self) { [weak panel] height in
                guard let panel, height > 0 else { return }
                let height = ceil(height)
                let frame = panel.frame
                guard frame.height != height else { return }
                panel.setFrame(CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height),
                               display: true)
            }
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.frame = rect
        panel.contentView = host
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(CGPoint(x: frame.midX - width / 2, y: frame.maxY - 8))
        }
        self.panel = panel
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}

private final class HUDWindow: NSPanel {
    override var canBecomeKey: Bool { true }
}

private struct HUDHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

@MainActor
struct RecordingHUD: View {
    @ObservedObject var recorder: Recorder
    let mic: MicMonitor   // observed only by HUDLevelMeter: it changes ten times a second

    @AppStorage("uiLang") private var uiLang = "he"
    @AppStorage("hudPanelOpacity") private var hudOpacity: Double = 0.90
    @AppStorage("hudCompactMode") private var isCompact: Bool = false
    @AppStorage("hudTalkingPoints") private var talkingPoints: String = ""

    @State private var showBackground = false
    @State private var showNotes = false

    private var isEn: Bool { uiLang == "en" }
    private var clampedOpacity: Double { min(0.98, max(0.70, hudOpacity)) }

    private func t(_ he: String, _ en: String) -> String {
        isEn ? en : he
    }

    var body: some View {
        VStack(spacing: isCompact ? 6 : 9) {
            if isCompact {
                compactBar
            } else {
                utilityTopStrip
                mainControlsRow
                if showNotes { notesControls }
                if showBackground { backgroundControls }
                if recorder.showPrompter && !recorder.script.isEmpty { prompterControls }
            }

            if let warning = recorder.captureWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.danger)
            }
            if let flash = recorder.flash {
                Text(flash)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.warning)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, isCompact ? 9 : 11)
        .background(
            Color(red: 0.067, green: 0.067, blue: 0.067).opacity(clampedOpacity),
            in: RoundedRectangle(cornerRadius: Theme.Radius.lg + 2, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.lg + 2, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
        .animation(Theme.Motion.snappy, value: isCompact)
        .animation(Theme.Motion.snappy, value: showNotes)
        .animation(Theme.Motion.snappy, value: showBackground)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .uiLanguage()
    }

    // MARK: - Top Reassurance & Appearance Strip

    private var utilityTopStrip: some View {
        HStack(spacing: 10) {
            invisibleBadge(compact: false)

            Spacer(minLength: 8)

            // Panel Opacity Slider (70% - 98%) so slides behind HUD stay visible
            HStack(spacing: 6) {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
                Slider(value: $hudOpacity, in: 0.70...0.98)
                    .frame(width: 82)
                    .controlSize(.mini)
                    .accessibilityLabel(t("שקיפות פאנל", "HUD opacity"))
                Text("\(Int((clampedOpacity * 100).rounded()))%")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 30, alignment: .trailing)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.white.opacity(0.06), in: Capsule())
            .help(t("שקיפות הפאנל (70%–98%) כדי לראות מצגת מאחוריו", "Panel opacity (70%–98%) to see slides behind it"))

            Button {
                withAnimation(Theme.Motion.snappy) {
                    isCompact = true
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "rectangle.compress.vertical")
                        .font(.system(size: 10, weight: .semibold))
                    Text(t("מצב קומפקטי", "Compact"))
                }
            }
            .buttonStyle(.sr(.secondary, size: .small))
            .help(t("כווץ לפס קומפקטי מינימלי", "Collapse to compact recording bar"))
        }
    }

    private func invisibleBadge(compact: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "eye.slash.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.success)
            Text(compact
                 ? t("לא מוקלט", "Not recorded")
                 : t("גלוי רק לך · לא מוקלט", "Only you see this · Not recorded"))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.90))
                .fixedSize()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Theme.success.opacity(0.12), in: Capsule())
        .overlay(
            Capsule().strokeBorder(Theme.success.opacity(0.28), lineWidth: 0.5)
        )
        .help(t("חלון זה מוחרג ברמת מערכת ההפעלה (\(L.ltr("sharingType = .none"))) ואינו מופיע בהקלטה",
                "Excluded at OS & ScreenCaptureKit level (sharingType = .none) — never recorded"))
    }

    // MARK: - Main & Compact Controls

    private var mainControlsRow: some View {
        HStack(spacing: 9) {
            recordingBadge
            Text(timeString(recorder.elapsed))
                .font(Theme.Typo.timer(19))
                .foregroundStyle(recorder.isPaused ? Theme.warning : .white)
            VStack(alignment: .leading, spacing: 3) {
                HUDLevelMeter(mic: mic).frame(width: 86, height: 6)
                Text(micLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(recorder.isCapturingMicAudio ? Theme.success : Color.secondary)
                    .fixedSize()
            }
            Spacer(minLength: 4)
            hudButton(recorder.isPaused ? "play.fill" : "pause.fill",
                      recorder.isPaused ? t("המשך", "Resume") : t("השהה", "Pause")) {
                Task { await recorder.togglePause() }
            }
            .disabled(recorder.transitioning)
            hudButton("scissors", t("מחק את המשפט האחרון", "Cut the last sentence")) { recorder.addMarker("cut_prev") }
            hudButton("bookmark.fill", t("סימנייה", "Bookmark")) { recorder.addMarker("mark") }
            hudButton("list.bullet.rectangle", t("נקודות דיבור והערות", "Quick talking points"), selected: showNotes) {
                withAnimation(Theme.Motion.snappy) {
                    showNotes.toggle()
                }
            }
            hudButton("text.alignleft", t("טלפרומפטר", "Teleprompter"),
                      selected: recorder.showPrompter && !recorder.script.isEmpty) {
                if recorder.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    recorder.showFlash(t("אין תסריט בטלפרומפטר — פתח נקודות דיבור", "No script loaded — open Quick Talking Points"))
                } else {
                    recorder.showPrompter.toggle()
                }
            }
            hudButton("person.crop.rectangle", t("רקע חי", "Live background"), selected: showBackground) {
                withAnimation(Theme.Motion.snappy) {
                    showBackground.toggle()
                }
            }
            sceneMenu
            hudButton("stop.fill", t("עצור הקלטה", "Stop recording"), tint: Theme.record) { Task { await recorder.stop() } }
        }
    }

    private var compactBar: some View {
        HStack(spacing: 9) {
            recordingBadge
            Text(timeString(recorder.elapsed))
                .font(Theme.Typo.timer(16))
                .foregroundStyle(recorder.isPaused ? Theme.warning : .white)
            HUDLevelMeter(mic: mic)
                .frame(width: 54, height: 5)
            invisibleBadge(compact: true)

            Spacer(minLength: 4)

            hudButton(recorder.isPaused ? "play.fill" : "pause.fill",
                      recorder.isPaused ? t("המשך", "Resume") : t("השהה", "Pause")) {
                Task { await recorder.togglePause() }
            }
            .disabled(recorder.transitioning)
            hudButton("scissors", t("מחק את המשפט האחרון", "Cut the last sentence")) { recorder.addMarker("cut_prev") }
            hudButton("bookmark.fill", t("סימנייה", "Bookmark")) { recorder.addMarker("mark") }
            hudButton("list.bullet.rectangle", t("נקודות דיבור", "Quick talking points"), selected: showNotes) {
                withAnimation(Theme.Motion.snappy) {
                    isCompact = false
                    showNotes = true
                }
            }
            hudButton("rectangle.expand.vertical", t("הרחב פאנל אולפן", "Expand full studio HUD")) {
                withAnimation(Theme.Motion.snappy) {
                    isCompact = false
                }
            }
            hudButton("stop.fill", t("עצור הקלטה", "Stop recording"), tint: Theme.record) { Task { await recorder.stop() } }
        }
    }

    // MARK: - Quick Talking-Points / Notes Drawer

    private var notesControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Label(t("נקודות דיבור והערות מהירות", "Quick Talking Points & Notes"), systemImage: "list.bullet.rectangle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))

                Spacer()

                Button {
                    appendBulletPoint()
                } label: {
                    Label(t("הוסף נקודה", "Add bullet"), systemImage: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(.white.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)

                if !talkingPoints.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        talkingPoints = ""
                    } label: {
                        Text(t("נקה", "Clear"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(.white.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    withAnimation(Theme.Motion.snappy) {
                        showNotes = false
                    }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .help(t("הסתר נקודות דיבור", "Collapse talking points"))
            }

            ZStack(alignment: .topLeading) {
                if talkingPoints.isEmpty {
                    Text(t("רשום כאן ראשי פרקים או נקודות לשיחה ליד המצלמה (גלוי רק לך)...",
                           "Jot quick bullet points or cues right next to your webcam (only visible to you)..."))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.38))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }

                TextEditor(text: $talkingPoints)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .frame(height: 92)
            }
            .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: Theme.Radius.sm + 2, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.sm + 2, style: .continuous)
                    .strokeBorder(.white.opacity(0.10), lineWidth: 0.5)
            )
        }
        .padding(.top, 2)
    }

    private func appendBulletPoint() {
        let trimmed = talkingPoints.trimmingCharacters(in: .newlines)
        if trimmed.isEmpty {
            talkingPoints = "• "
        } else {
            talkingPoints = trimmed + "\n• "
        }
    }

    private var micLabel: String {
        if recorder.isCapturingMicAudio { return t("מקליט קול", "Mic Live") }
        return recorder.isPaused ? t("מיקרופון מושהה", "Mic Paused") : t("ממתין למיקרופון", "Waiting for Mic")
    }

    private var recordingBadge: some View {
        HStack(spacing: 5) {
            TimelineView(.animation(minimumInterval: 1.0 / 4, paused: recorder.isPaused || recorder.transitioning)) { context in
                let pulse = 0.7 + 0.3 * cos(context.date.timeIntervalSinceReferenceDate * 4)
                Circle()
                    .fill(recorder.isPaused ? Theme.warning : Theme.record)
                    .opacity(recorder.isPaused ? 1 : pulse)
                    .frame(width: 9, height: 9)
            }
            Text(recorder.isPaused ? t("מושהה", "PAUSED") : "REC")
                .font(.caption.weight(.heavy))
                .fixedSize()
        }
    }

    private var sceneMenu: some View {
        Menu {
            ForEach(TemplatePreset.builtIn.filter { ["loom", "studio", "present", "podcast", "screen"].contains($0.layout) }) { preset in
                Button {
                    recorder.switchLiveLayout(preset.layout)
                } label: {
                    Label(preset.displayName, systemImage: recorder.activeLayout == preset.layout ? "checkmark" : preset.icon)
                }
            }
        } label: {
            buttonImage("square.stack", tint: .white, selected: false)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(t("החלף סצנה חיה", "Switch live scene"))
        .accessibilityLabel(t("החלף סצנה חיה", "Switch live scene"))
    }

    private var backgroundControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                ForEach(BackgroundMode.allCases) { mode in
                    Button {
                        if mode == .image, recorder.liveBackground.imagePath == nil {
                            chooseBackgroundImage()
                        } else {
                            editBackground { $0.mode = mode }
                        }
                    } label: {
                        Label(mode.label, systemImage: mode.icon)
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .srChip(isOn: mode == recorder.liveBackground.mode)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }

            switch recorder.liveBackground.mode {
            case .blur:
                HStack(spacing: 8) {
                    Text(t("עוצמת טשטוש", "Blur strength")).font(.caption)
                    Slider(value: Binding(
                        get: { recorder.liveBackground.blurStrength },
                        set: { value in editBackground { $0.blurStrength = value } }
                    ), in: 0.15...1)
                    .frame(width: 160)
                    .accessibilityLabel(t("עוצמת טשטוש", "Blur strength"))
                }
            case .gradient:
                Picker(t("גרדיאנט", "Gradient"), selection: Binding(
                    get: { recorder.liveBackground.gradientPreset },
                    set: { value in editBackground { $0.gradientPreset = value } }
                )) {
                    Text(t("חצות", "Midnight")).tag("midnight")
                    Text(t("אוקיינוס", "Ocean")).tag("ocean")
                    Text(t("שקיעה", "Sunset")).tag("sunset")
                    Text(t("אזמרגד", "Emerald")).tag("emerald")
                    Text(t("סגול", "Purple")).tag("purple")
                }
                .pickerStyle(.segmented)
            case .image:
                Button(t("בחר תמונה", "Choose image"), action: chooseBackgroundImage)
                    .font(.caption)
            default:
                EmptyView()
            }
        }
    }

    private var prompterControls: some View {
        VStack(spacing: 7) {
            ScrollingTeleprompter(scroll: recorder.prompterScroll, text: recorder.script, fontSize: recorder.prompterFontSize)
                .frame(height: 150)
            HStack(spacing: 12) {
                hudButton(recorder.prompterRunning ? "pause.circle" : "play.circle",
                          recorder.prompterRunning ? t("השהה גלילה", "Pause scrolling") : t("הפעל גלילה", "Start scrolling")) {
                    recorder.prompterRunning.toggle()
                }
                hudButton("backward.end", t("לתחילת התסריט", "Return to script start")) { recorder.prompterScroll.offset = 0 }
                Slider(value: $recorder.prompterSpeed, in: 0.2...4) {
                    Text(t("מהירות גלילה", "Scroll speed"))
                }
                .labelsHidden()
                .frame(width: 130)
                Spacer()
                hudButton("textformat.size.smaller", t("הקטן טקסט", "Smaller text")) {
                    recorder.prompterFontSize = max(16, recorder.prompterFontSize - 2)
                }
                hudButton("textformat.size.larger", t("הגדל טקסט", "Larger text")) {
                    recorder.prompterFontSize = min(48, recorder.prompterFontSize + 2)
                }
            }
        }
    }

    private func editBackground(_ edit: (inout BackgroundConfig) -> Void) {
        var config = recorder.liveBackground
        edit(&config)
        recorder.updateLiveBackground(config)
    }

    private func chooseBackgroundImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                editBackground {
                    $0.imagePath = url.path
                    $0.mode = .image
                }
            }
        }
    }

    private func hudButton(_ icon: String, _ help: String, tint: Color = .white, selected: Bool = false,
                           _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon) }
            .buttonStyle(.srIcon(size: 28, selected: selected, tint: tint == .white ? nil : tint, circle: false))
            .help(help)
            .accessibilityLabel(help)
    }

    private func buttonImage(_ icon: String, tint: Color, selected: Bool) -> some View {
        Image(systemName: icon)
            .font(.system(size: 12.5, weight: .semibold))
            .frame(width: 28, height: 28)
            .background(.white.opacity(selected ? 0.16 : 0.05), in: RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 0.5) }
            .foregroundStyle(tint == .white ? Color.white.opacity(0.85) : tint)
    }
}

private struct HUDLevelMeter: View {
    @ObservedObject var mic: MicMonitor
    var body: some View { LevelMeter(level: mic.level) }
}

/// The scroll position moves five times a second, so only the prompter itself observes it.
@MainActor
final class PrompterScroll: ObservableObject {
    @Published var offset: CGFloat = 0
}

private struct ScrollingTeleprompter: View {
    @ObservedObject var scroll: PrompterScroll
    let text: String
    let fontSize: CGFloat
    var body: some View { Teleprompter(text: text, offset: scroll.offset, fontSize: fontSize) }
}

struct Teleprompter: View {
    let text: String
    let offset: CGFloat
    let fontSize: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let readingLine = geometry.size.height * 0.3
            Text(text)
                .font(.system(size: fontSize, weight: .semibold))
                .multilineTextAlignment(.center)
                .lineSpacing(6)
                .frame(width: geometry.size.width)
                .fixedSize(horizontal: false, vertical: true)
                .offset(y: readingLine - offset)
                .animation(.linear(duration: 0.2), value: offset)
            Rectangle()
                .fill(.yellow.opacity(0.5))
                .frame(height: 1)
                .offset(y: readingLine - 4)
                .accessibilityHidden(true)
        }
        .clipped()
    }
}

struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { geometry in
            let fillWidth = geometry.size.width * CGFloat(min(1, max(0, level)))
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.surfacePressed)
                LinearGradient(colors: [Theme.success, Theme.success, Theme.warning, Theme.danger], startPoint: .leading, endPoint: .trailing)
                    .mask(alignment: .leading) { Rectangle().frame(width: fillWidth) }
                    .clipShape(Capsule())
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityLabel(tr("עוצמת מיקרופון", "Microphone level"))
        .accessibilityValue("\(Int(min(1, max(0, level)) * 100))%")
    }
}
