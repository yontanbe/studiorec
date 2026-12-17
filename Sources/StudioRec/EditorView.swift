import SwiftUI
import AVFoundation
import AppKit
import UniformTypeIdentifiers

// MARK: - נגן תצוגה מקדימה

final class PlayerNSView: NSView {
    let playerLayer = AVPlayerLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = playerLayer
        wantsLayer = true
        playerLayer.backgroundColor = NSColor.black.cgColor
    }
    required init?(coder: NSCoder) { fatalError() }
}

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    var fill = false
    func makeNSView(context: Context) -> PlayerNSView {
        let v = PlayerNSView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        return v
    }
    func updateNSView(_ v: PlayerNSView, context: Context) {
        v.playerLayer.player = player
        v.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
    }
}

/// מסך ומיקרופון בנגן אחד, מצלמה בנגן מסונכרן. תומך במעבר A/B בין סאונד אולפן למקור ובדילוג אוטומטי על חיתוכים.
@MainActor
final class PreviewModel: ObservableObject {
    let main = AVPlayer()
    let cam = AVPlayer()
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var playing = false
    @Published var useStudioAudio = true
    var cuts: [Cut] = []
    var trimStart = 0.0
    var trimEnd: Double?
    private var observer: Any?

    func load(
        _ s: RecSession,
        useBackground: Bool,
        useStudioAudio: Bool? = nil,
        includeSystemAudio: Bool = true
    ) async {
        let targetStudio = useStudioAudio ?? self.useStudioAudio
        self.useStudioAudio = targetStudio
        pause()

        let comp = AVMutableComposition()
        let screen = AVURLAsset(url: s.file("screen.mov"))
        let micName = (targetStudio && s.has("mic_clean.wav")) ? "mic_clean.wav" : "mic.wav"
        let audio = AVURLAsset(url: s.file(micName))
        var dur = 0.0
        do {
            if s.has("screen.mov") {
                let vd = try await screen.load(.duration)
                if let v = try await screen.loadTracks(withMediaType: .video).first {
                    let t = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                    try t?.insertTimeRange(CMTimeRange(start: .zero, duration: vd), of: v, at: .zero)
                    dur = max(dur, vd.seconds)
                }
                if includeSystemAudio, let sysA = try await screen.loadTracks(withMediaType: .audio).first {
                    let t = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                    try t?.insertTimeRange(CMTimeRange(start: .zero, duration: vd), of: sysA, at: .zero)
                }
            }
            if s.has(micName), let a = try await audio.loadTracks(withMediaType: .audio).first {
                let ad = try await audio.load(.duration)
                let t = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                try t?.insertTimeRange(CMTimeRange(start: .zero, duration: ad), of: a, at: .zero)
                dur = max(dur, ad.seconds)
            }
        } catch {
            print("preview load error", error)
        }

        let camFile = (useBackground && s.has("camera_bg.mov")) ? "camera_bg.mov" : "camera.mov"
        if s.has(camFile) {
            let camAsset = AVURLAsset(url: s.file(camFile))
            if let cd = try? await camAsset.load(.duration), cd.seconds.isFinite {
                dur = max(dur, cd.seconds)
            }
            cam.replaceCurrentItem(with: AVPlayerItem(asset: camAsset))
            cam.isMuted = true
        } else {
            cam.replaceCurrentItem(with: nil)
        }

        duration = dur
        main.replaceCurrentItem(with: AVPlayerItem(asset: comp))

        if let o = observer { main.removeTimeObserver(o) }
        observer = main.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        seek(max(time, trimStart))
    }

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        time = t
        guard playing else { return }
        if t < trimStart - 0.05 {
            seek(trimStart)
        } else if let c = cuts.first(where: { $0.accepted && t >= $0.start && t < $0.end - 0.03 }) {
            seek(c.end)
        } else if let e = trimEnd, t >= e {
            pause()
        } else if duration > 0, t >= duration - 0.05 {
            pause()
        }
    }

    func seek(_ t: Double) {
        let clamped = max(0, duration > 0 ? min(t, duration) : t)
        let ct = CMTime(seconds: clamped, preferredTimescale: 600)
        main.seek(to: ct, toleranceBefore: .zero, toleranceAfter: .zero)
        cam.seek(to: ct, toleranceBefore: .zero, toleranceAfter: .zero)
        time = clamped
    }

    func toggle() {
        if playing {
            pause()
        } else {
            play()
        }
    }

    func play() {
        cam.seek(to: main.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
        main.play()
        cam.play()
        playing = true
    }

    func pause() {
        main.pause()
        cam.pause()
        playing = false
    }
}

// MARK: - מצב ממשק ששורד החלפת שפה

/// UI state that must survive a rebuild of `EditorView` (the main window re-creates the editor with
/// `.id("<session>|<uiLang>")` whenever the interface language flips). Single slot: only the session
/// currently being edited is kept, so switching to another recording releases the old player.
@MainActor
final class EditorSessionState: ObservableObject {
    private static var current: EditorSessionState?

    static func shared(for sessionID: String) -> EditorSessionState {
        if let existing = current, existing.sessionID == sessionID { return existing }
        let fresh = EditorSessionState(sessionID: sessionID)
        current = fresh
        return fresh
    }

    let sessionID: String
    let preview = PreviewModel()
    let studio = MagicStudioUIState()

    @Published var markIn: Double? = nil
    @Published var aiInstruction = ""
    @Published var showLog = false
    @Published var showAIAuth = false
    @Published var showMagicStudio = false
    @Published var showSavePreset = false
    @Published var newPresetName = ""
    @Published var expandedAnimationID: String? = nil

    private init(sessionID: String) { self.sessionID = sessionID }
}

// MARK: - העורך

struct EditorView: View {
    let session: RecSession
    @EnvironmentObject var engine: EngineRunner
    @EnvironmentObject var aiAuth: AIAuthManager

    // The main window rebuilds this view (`.id(... | uiLang)`) when the UI language changes.
    // Everything the user could lose by that (playhead, pending cut mark, typed AI instruction,
    // open sheets, Magic Studio selection) lives in `state`, which outlives the rebuild.
    // `edit` / `segments` are persisted to disk on every change and reloaded in `.task`.
    @ObservedObject private var state: EditorSessionState
    @ObservedObject private var preview: PreviewModel
    @State private var edit = EditState()
    @State private var segments: [Segment] = []
    @State private var loaded = false
    /// The three panes are laid out one per turn of the run loop: all at once froze the app for a third of a second.
    @State private var panesShown = 0
    @StateObject private var media = TimelineMedia()

    @State private var customPresets: [TemplatePreset] = []
    @State private var hadCleanAudio = false
    @Environment(\.layoutDirection) private var layoutDirection

    init(session: RecSession) {
        self.session = session
        let shared = EditorSessionState.shared(for: session.id)
        _state = ObservedObject(wrappedValue: shared)
        _preview = ObservedObject(wrappedValue: shared.preview)
    }

    private var hasCam: Bool { session.has("camera.mov") }
    private var hasScreen: Bool { session.has("screen.mov") }
    private var hasCleanAudio: Bool { session.has("mic_clean.wav") }

    private var activeProvider: AIProviderKind {
        AIProviderKind(rawValue: edit.aiProvider) ?? aiAuth.selectedProvider
    }

    private var allPresets: [TemplatePreset] {
        TemplatePreset.builtIn + customPresets
    }

    var body: some View {
        // HSplitView does not reliably mirror with the layout direction, so the pane order is decided
        // here: LTR = [stage | transcript | inspector], RTL = [inspector | transcript | stage].
        // Each pane then gets the real UI direction back so its own content mirrors normally.
        let uiDirection = layoutDirection
        HSplitView {
            if uiDirection == .rightToLeft {
                inspectorPane.environment(\.layoutDirection, uiDirection)
                transcriptPane.environment(\.layoutDirection, uiDirection)
                stagePane.environment(\.layoutDirection, uiDirection)
            } else {
                stagePane.environment(\.layoutDirection, uiDirection)
                transcriptPane.environment(\.layoutDirection, uiDirection)
                inspectorPane.environment(\.layoutDirection, uiDirection)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .background(Theme.canvas)
        .tint(Theme.accent)
        .task {
            while panesShown < 3 {
                try? await Task.sleep(nanoseconds: 30_000_000)
                if Task.isCancelled { return }
                panesShown += 1
            }
        }
        .task(id: "\(hasCleanAudio)|\(engine.running)") { await media.load(session) }
        .task {
            customPresets = TemplatePreset.loadCustom()
            var loadedEdit = EditState.load(session)
            if AIProviderKind(rawValue: loadedEdit.aiProvider) == nil {
                loadedEdit.aiProvider = aiAuth.selectedProvider.rawValue
            }
            edit = loadedEdit
            segments = Segments.load(session)
            hadCleanAudio = hasCleanAudio
            syncPreviewState()
            loaded = true
            if session.needsPrepare {
                // A language-switch rebuild re-runs this task; never start a second "prepare".
                if !engine.running { engine.run("prepare", session: session) }
            } else {
                await preview.load(
                    session,
                    useBackground: edit.background != "none",
                    useStudioAudio: hasCleanAudio,
                    includeSystemAudio: edit.includeSystemAudio
                )
            }
        }
        .onChange(of: edit) { _, e in
            guard loaded else { return }
            e.save(session)
            syncPreviewState()
        }
        .onChange(of: edit.includeSystemAudio) { _, inc in
            guard loaded else { return }
            Task { await reloadPreviewPreservingTime(includeSystemAudio: inc) }
        }
        .onChange(of: engine.running) { _, running in
            guard !running else { return }
            loaded = false
            edit = EditState.load(session)
            segments = Segments.load(session)
            let newlyClean = !hadCleanAudio && hasCleanAudio
            hadCleanAudio = hasCleanAudio
            syncPreviewState()
            loaded = true
            Task {
                await preview.load(
                    session,
                    useBackground: edit.background != "none",
                    useStudioAudio: newlyClean ? true : preview.useStudioAudio,
                    includeSystemAudio: edit.includeSystemAudio
                )
            }
        }
        .onChange(of: engine.detail) { _, _ in
            // The transcript is ready long before the export ends: show it as soon as it is on disk.
            if loaded, engine.running, segments.isEmpty { segments = Segments.load(session) }
        }
        .onDisappear { preview.pause() }
        .sheet(isPresented: $state.showAIAuth) {
            AIAuthSheet()
                .environmentObject(aiAuth)
                .environment(\.layoutDirection, uiDirection)
        }
        .sheet(isPresented: $state.showMagicStudio) {
            AIMagicStudioView(
                preview: preview,
                edit: $edit,
                segments: $segments,
                session: session,
                ui: state.studio
            )
            .environmentObject(engine)
            .environmentObject(aiAuth)
            .environment(\.layoutDirection, uiDirection)
        }
    }

    private var stagePane: some View {
        Group { if panesShown >= 1 { stageColumn } else { Color.clear } }
            .frame(minWidth: 440, maxWidth: .infinity)
            .background(Theme.canvas)
    }

    private var stageColumn: some View {
        VStack(spacing: 0) {
            header
            VStack(spacing: Theme.Space.md) {
                stage
                transport
                TimelineBar(
                    duration: preview.duration,
                    time: preview.time,
                    edit: edit,
                    segments: segments,
                    markers: session.markers,
                    markIn: state.markIn,
                    clips: edit.clips,
                    thumbs: media.thumbs,
                    peaks: media.peaks
                ) { preview.seek($0) }
            }
            .padding(.horizontal, Theme.Space.lg)
            .padding(.top, Theme.Space.md)
            aiBar
                .padding(.horizontal, Theme.Space.lg)
                .padding(.top, Theme.Space.md)
                .padding(.bottom, Theme.Space.lg)
        }
    }

    private var transcriptPane: some View {
        Group { if panesShown >= 2 { transcriptPanel } else { Color.clear } }
            .frame(minWidth: 210, idealWidth: 330, maxWidth: 440)
            .background(Theme.canvasDeep)
    }

    private var inspectorPane: some View {
        Group { if panesShown >= 3 { inspector } else { Color.clear } }
            .frame(minWidth: 240, idealWidth: 340, maxWidth: 420)
            .background(Theme.canvasDeep)
    }

    private func syncPreviewState() {
        preview.cuts = edit.cuts.filter(\.accepted)
        preview.trimStart = edit.trimStart
        preview.trimEnd = edit.trimEnd
    }

    private func saveAndRun(
        _ cmd: String,
        useEdit: Bool = false,
        provider: AIProviderKind? = nil,
        args: [String] = []
    ) {
        if session.has("edit.json") {
            edit.save(session)
        }
        engine.run(cmd, session: session, edit: useEdit ? edit : nil, provider: provider, args: args)
    }

    private func reloadPreviewPreservingTime(
        useStudioAudio: Bool? = nil,
        includeSystemAudio: Bool? = nil
    ) async {
        let savedTime = preview.time
        let wasPlaying = preview.playing
        await preview.load(
            session,
            useBackground: edit.background != "none",
            useStudioAudio: useStudioAudio ?? preview.useStudioAudio,
            includeSystemAudio: includeSystemAudio ?? edit.includeSystemAudio
        )
        preview.seek(savedTime)
        if wasPlaying { preview.play() }
    }

    // MARK: - כותרת

    private var header: some View {
        SRTopBar(reservesWindowControls: true) {
            VStack(alignment: .leading, spacing: 1) {
                Text(session.title)
                    .font(Theme.Typo.heading)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text(statusLine)
                    .font(Theme.Typo.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
        } trailing: {
            magicStudioLauncherButton(compact: true)
            Button {
                saveAndRun("export_audio", args: ["--title", session.title])
            } label: {
                Label(tr("ייצוא MP3", "Export MP3"), systemImage: "waveform")
                    .lineLimit(1)
            }
            .buttonStyle(.sr(.secondary, size: .small))
            .disabled(engine.running || !session.has("mic.wav"))
            .help(tr("מייצא podcast.mp3 (192kbps, -14 LUFS) לתיקיית ההקלטה", "Export MP3 (podcast audio): writes podcast.mp3 (192 kbps, -14 LUFS) to the recording folder"))
            SessionActions(session: session)
        }
    }

    private func magicStudioLauncherButton(compact: Bool) -> some View {
        Button {
            state.showMagicStudio = true
        } label: {
            Label(compact ? tr("✨ אולפן קסם AI", "✨ Magic Studio")
                          : tr("✨ אולפן קסם AI (פרמייר + 3+3 קליפים)", "✨ Open AI Magic Studio"),
                  systemImage: "sparkles.tv.fill")
                .lineLimit(1)
        }
        .buttonStyle(.sr(.primary, size: compact ? .small : .regular))
        .help(tr("פתח את חלון העריכה והקליפים המתקדם בסגנון Premiere", "Open Premiere-style AI Magic Studio & 3+3 Clips"))
    }

    private var statusLine: String {
        var parts: [String] = []
        if hasScreen { parts.append(tr("מסך", "Screen")) }
        if hasCam { parts.append(tr("מצלמה", "Camera")) }
        parts.append(tr("מיקרופון", "Mic"))
        if hasCleanAudio { parts.append(tr("סאונד אולפן", "Studio audio")) }
        if !segments.isEmpty { parts.append(tr("תמלול", "Transcript")) }
        let acceptedCuts = edit.cuts.filter(\.accepted)
        if !acceptedCuts.isEmpty { parts.append(tr("\(acceptedCuts.count) חיתוכים", "\(acceptedCuts.count) cuts")) }
        if !edit.animations.isEmpty { parts.append(tr("\(edit.animations.count) אנימציות", "\(edit.animations.count) animations")) }
        if !edit.clips.isEmpty { parts.append(tr("\(edit.clips.count) קליפים", "\(edit.clips.count) clips")) }
        if session.has("final.mp4") { parts.append(tr("סרטון מוכן", "Video ready")) }
        return parts.joined(separator: " · ")
    }

    // MARK: - במה + אנימציות חיות

    private var stage: some View {
        StageMonitorView(
            preview: preview,
            edit: $edit,
            segments: segments,
            hasCam: hasCam,
            hasScreen: hasScreen
        )
        .frame(minHeight: 260)
    }

    private var currentIndex: Int? {
        segments.firstIndex { preview.time >= $0.start && preview.time < $0.end }
    }

    // MARK: - שליטה + Studio Audio A/B

    private var transport: some View {
        // Play + timecode are a transport cluster: always LTR. The trim/cut buttons mirror with the UI.
        // When the stage pane is narrow (1100pt window, Hebrew labels) the buttons wrap to a second row.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                playCluster
                Spacer(minLength: 8)
                trimButtons
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    playCluster
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    trimButtons
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var playCluster: some View {
        HStack(spacing: 10) {
            Button { preview.toggle() } label: {
                Image(systemName: preview.playing ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.srIcon(size: 34, selected: false, tint: Theme.textPrimary))
            .accessibilityLabel(preview.playing ? tr("השהה", "Pause") : tr("נגן", "Play"))
            .help(preview.playing ? tr("השהה", "Pause") : tr("נגן", "Play"))

            Text("\(timeString(preview.time)) / \(timeString(preview.duration))")
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
                .fixedSize()

            if hasCleanAudio {
                SRSegmented(
                    selection: Binding(
                        get: { preview.useStudioAudio },
                        set: { next in
                            Task { await reloadPreviewPreservingTime(useStudioAudio: next) }
                        }
                    ),
                    segments: [SRSegment(true, tr("אולפן", "Studio")), SRSegment(false, tr("מקור", "Original"))],
                    compact: true
                )
                .frame(width: 150)
                .help(tr("השווה A/B בין סאונד אולפני מעובד לבין המיקרופון המקורי", "A/B compare processed Studio audio vs Original mic"))
            }
        }
        .ltrIsland()
    }

    private var trimButtons: some View {
        HStack(spacing: 8) {
            Button(tr("התחלה כאן", "Start here")) { edit.trimStart = preview.time }
                .buttonStyle(.sr(.secondary, size: .small))
            Button(tr("סוף כאן", "End here")) { edit.trimEnd = preview.time }
                .buttonStyle(.sr(.secondary, size: .small))
            if let m = state.markIn {
                Button(tr("חתוך עד כאן", "Cut to here")) {
                    addCut(m, preview.time)
                    state.markIn = nil
                }
                .buttonStyle(.sr(.destructive, size: .small))
            } else {
                Button(tr("סמן חיתוך", "Mark cut")) { state.markIn = preview.time }
                    .buttonStyle(.sr(.secondary, size: .small))
            }
            Menu(tr("אפס", "Reset")) {
                Button(tr("רק חיתוכים ידניים", "Manual cuts only")) {
                    edit.cuts.removeAll { $0.source == nil }
                }
                Button(tr("חיתוכים של AI", "AI cuts")) {
                    edit.cuts.removeAll {
                        let src = $0.source ?? ""
                        return src.hasPrefix("claude") || src.hasPrefix("ai")
                    }
                }
                Button(tr("אנימציות של AI", "AI animations")) {
                    edit.animations.removeAll { $0.source == "ai" }
                }
                Button(tr("הכל, כולל התחלה וסוף", "Everything incl. start and end")) {
                    edit.cuts = []
                    edit.trimStart = 0
                    edit.trimEnd = nil
                    state.markIn = nil
                }
            }
            .fixedSize()
        }
    }

    private func addCut(_ a: Double, _ b: Double, source: String? = nil) {
        let s = min(a, b), e = max(a, b)
        guard e - s > 0.05 else { return }
        edit.cuts.append(Cut(start: s, end: e, source: source))
        edit.cuts.sort { $0.start < $1.start }
    }

    // MARK: - 4-Provider AI Bar (כמו T3 Code)

    /// The one button: removes stumbles and irrelevant parts, studio-levels the voice, burns captions,
    /// and produces the final video plus 3 Reels and 3 Stories.
    private var oneClickButton: some View {
        Button {
            if aiAuth.status(for: activeProvider).authenticated { edit.claudeAuto = true }
            saveAndRun("director_all", useEdit: true, provider: activeProvider)
        } label: {
            // While a job runs the button says so itself: a button that only turns grey looks like a click that was lost.
            if engine.running {
                VStack(spacing: 5) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(tr("עובד על זה...", "Working on it...")).font(.headline)
                        if let eta = engine.etaSeconds {
                            Text(tr("נותרו ~\(durationLabel(eta))", "~\(durationLabel(eta)) left")).font(.callout.monospacedDigit())
                        }
                    }
                    Text(engine.detail.isEmpty ? engine.step : engine.detail).font(.caption).lineLimit(1)
                    ProgressView(value: engine.progress)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            } else {
            VStack(spacing: 3) {
                Label(tr("עשה הכל בלחיצה אחת", "Do everything in one click"), systemImage: "wand.and.stars")
                    .font(.headline)
                Text(tr("מוריד גמגומים וחלקים לא רלוונטיים · סאונד אולפן · כתוביות · 3 ריל + 3 סטורי",
                        "Removes stumbles & off-topic parts · studio sound · captions · 3 Reels + 3 Stories"))
                    .font(.caption)
                    .opacity(0.85)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            }
        }
        .buttonStyle(.sr(.primary, size: .regular))
        .disabled(engine.running)
    }

    private var aiBar: some View {
        let p = activeProvider
        let st = aiAuth.status(for: p)

        return VStack(alignment: .leading, spacing: 10) {
            oneClickButton
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(Theme.accent)
                Text(tr("עורך ואנימטור AI", "AI Editor & Animator"))
                    .font(Theme.Typo.heading)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)

                Spacer()

                magicStudioLauncherButton(compact: true)

                // בורר 4 כלי ה-AI עם נקודת סטטוס
                Menu {
                    ForEach(AIProviderKind.allCases) { kind in
                        let kst = aiAuth.status(for: kind)
                        Button {
                            aiAuth.select(kind)
                            edit.aiProvider = kind.rawValue
                        } label: {
                            HStack {
                                Image(systemName: kst.authenticated ? "checkmark.circle.fill" : (kst.installed ? "exclamationmark.circle" : "circle.dashed"))
                                Text(kind.displayName)
                            }
                        }
                    }
                    Divider()
                    Button {
                        state.showAIAuth = true
                    } label: {
                        Label(tr("נהל חיבורים והתחברות...", "Manage connections & sign in..."), systemImage: "person.badge.key")
                    }
                } label: {
                    HStack(spacing: 6) {
                        SRStatusDot(tone: st.authenticated ? .success : (st.installed ? .warning : .neutral), size: 7)
                        Image(systemName: p.icon)
                            .font(.caption)
                        Text(p.displayName)
                            .font(.caption.weight(.semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .srChip(isOn: false)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel(tr("בחר כלי AI", "Choose AI tool"))

                Button {
                    state.showAIAuth = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.srIcon(size: 26, circle: false))
                .help(tr("חיבורי AI (\(aiAuth.connectedCount)/4 מחוברים)", "AI Connections (\(aiAuth.connectedCount)/4 connected)"))
                .accessibilityLabel(tr("חיבורי AI", "AI Connections"))
            }

            HStack {
                TextField(
                    tr("למשל: תמחק את החלק על המחיר, תוריד גמגומים, תקצר את הפתיחה",
                       "e.g. remove the part about pricing, drop the stumbles, tighten the intro"),
                    text: $state.aiInstruction,
                    axis: .vertical
                )
                .srField()
                .lineLimit(1...3)
                .onSubmit(runAIEdit)
                .accessibilityLabel(tr("הוראה ל-AI", "AI instruction"))

                Button(tr("בצע", "Apply"), action: runAIEdit)
                    .buttonStyle(.sr(.primary, size: .small))
                    .disabled(engine.running || state.aiInstruction.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .disabled(engine.running)

            HStack(spacing: 8) {
                Button {
                    saveAndRun("ai_edit", provider: p, args: ["--auto"])
                } label: {
                    Label(tr("נקה גמגומים וטייקים", "Clean Stumbles & Retakes"), systemImage: "wand.and.stars")
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .disabled(engine.running)

                Button {
                    saveAndRun("ai_animate", provider: p)
                } label: {
                    Label(tr("הצע אנימציות למצגת", "Auto Presentation Animations"), systemImage: "sparkles.rectangle.stack")
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .disabled(engine.running)

                Spacer(minLength: 0)
            }

            HStack(spacing: 10) {
                Toggle(tr("פקודות קוליות (קלוד מחק)", "Voice commands (Claude delete)"), isOn: $edit.voiceCommands)
                    .toggleStyle(.checkbox)
                    .lineLimit(1)

                Spacer(minLength: 8)

                if engine.running {
                    Button(tr("עצור", "Stop")) { engine.cancel() }
                        .buttonStyle(.sr(.destructive, size: .small))
                } else if segments.isEmpty {
                    SRBadge(tr("התמלול ירוץ אוטומטית", "Transcript runs automatically"), icon: "text.bubble", tone: .neutral)
                }
            }
            .font(.callout)
        }
        .srCard(padding: Theme.Space.md, radius: Theme.Radius.xl, style: .flat, stroke: Theme.hairlineStrong)
        .srAnimated(engine.running)
    }

    private func runAIEdit() {
        let text = state.aiInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !engine.running else { return }
        saveAndRun("ai_edit", provider: activeProvider, args: ["--instruction", text])
        state.aiInstruction = ""
    }

    // MARK: - תמלול

    private var transcriptPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            SRPanelHeader(tr("תמלול", "Transcript"), icon: "text.bubble") {
                Text(tr("\(segments.count) קטעים", "\(segments.count) segments"))
                    .font(Theme.Typo.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            Text(tr("לחץ על זמן כדי לקפוץ. מספריים מוחקים קטע. אפשר לתקן טקסט והכתוביות יתעדכנו.",
                    "Click a time to jump. Scissors cut a segment. Edit text and captions update."))
                .font(Theme.Typo.caption)
                .foregroundStyle(Theme.textTertiary)
                .padding(.horizontal, Theme.Space.md)
                .padding(.vertical, Theme.Space.sm)

            if segments.isEmpty {
                Spacer(minLength: 0)
                SREmptyState(
                    icon: "text.bubble",
                    title: tr("אין עדיין תמלול", "No transcript yet"),
                    message: tr("לחץ \"ייצא\" ותמלול, חיתוכים וכתוביות יקרו אוטומטית", "Press Export: transcript, cuts and captions run automatically")
                )
                Spacer(minLength: 0)
            } else {
                ScrollViewReader { proxy in
                    List {
                        ForEach(segments.indices, id: \.self) { i in
                            row(i).id(i)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .onChange(of: currentIndex) { _, idx in
                        if preview.playing, let idx {
                            withAnimation(Theme.Motion.spring) { proxy.scrollTo(idx, anchor: .center) }
                        }
                    }
                }
            }
        }
        .overlay(alignment: .leading) { SRDivider(vertical: true) }
    }

    private func row(_ i: Int) -> some View {
        let s = segments[i]
        let cut = cutFor(s)
        let active = currentIndex == i
        return HStack(alignment: .top, spacing: 8) {
            Button(timeString(s.start)) { preview.seek(s.start) }
                .buttonStyle(.borderless)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .ltrIsland()
            TextField("", text: Binding(
                get: { i < segments.count ? segments[i].text : "" },
                set: { v in
                    guard i < segments.count else { return }
                    segments[i].text = v
                    Segments.save(segments, session)
                }), axis: .vertical)
                .textFieldStyle(.plain)
                .strikethrough(cut != nil)
                .foregroundStyle(cut != nil ? .secondary : .primary)
                .accessibilityLabel(tr("טקסט הקטע", "Segment text"))
                // The transcript is in the clip's spoken language, whatever language the UI is in.
                .environment(\.layoutDirection, L.direction(for: edit.lang))
                .frame(maxWidth: .infinity, alignment: .leading)
            if let c = cut, let src = c.source {
                Text(cutSourceDisplayName(src))
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.warning)
                    .padding(.horizontal, 4)
                    .background(Theme.warning.opacity(0.18), in: Capsule())
                    .help(c.reason ?? "")
            }
            Button { toggleCut(s) } label: {
                Image(systemName: cut != nil ? "arrow.uturn.backward" : "scissors")
            }
            .buttonStyle(.borderless)
            .help(cut != nil ? tr("החזר את הקטע", "Restore segment") : tr("מחק את הקטע", "Cut segment"))
            .accessibilityLabel(cut != nil ? tr("החזר את הקטע", "Restore segment") : tr("מחק את הקטע", "Cut segment"))
        }
        .padding(.vertical, 3)
        .listRowBackground(active ? Theme.accentSoft : Color.clear)
    }

    private func cutFor(_ s: Segment) -> Cut? {
        edit.cuts.first { $0.accepted && $0.start <= s.start + 0.05 && $0.end >= s.end - 0.05 }
    }

    private func anyCutIndex(for s: Segment) -> Int? {
        edit.cuts.firstIndex { $0.start <= s.start + 0.05 && $0.end >= s.end - 0.05 }
    }

    private func isCut(_ s: Segment) -> Bool { cutFor(s) != nil }

    private func toggleCut(_ s: Segment) {
        if let idx = anyCutIndex(for: s) {
            if edit.cuts[idx].accepted {
                if edit.cuts[idx].source == nil {
                    edit.cuts.remove(at: idx)
                } else {
                    edit.cuts[idx].accepted = false
                }
            } else {
                edit.cuts[idx].accepted = true
            }
        } else {
            addCut(s.start, s.end)
        }
    }

    // MARK: - Inspector

    private var inspector: some View {
        VStack(spacing: 0) {
        SRPanelHeader(tr("מאפיינים", "Inspector"), icon: "slider.horizontal.3")
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                templateAndStageCard
                socialClipsCard
                animationsCard
                backgroundCard
                brandingIntroOutroCard
                captionsCard
                audioAndEditingCard
                actionsCard
                statusAndLogCard
                readyVideoCard
                readyAudioCard
            }
            .padding(Theme.Space.md)
        }
        }
        .overlay(alignment: .leading) { SRDivider(vertical: true) }
    }

    // MARK: Social & Story Clips (3+3) Card

    private var socialClipsCard: some View {
        let socialCount = edit.clips.filter { $0.kind == "social" }.count
        let storyCount = edit.clips.filter { $0.kind == "story" }.count
        let renderedCount = edit.clips.filter { session.resolvedClipURL($0) != nil }.count

        return card(tr("קליפים לרשתות וסטורי (3+3)", "Social & Story Clips (3+3)")) {
            HStack(spacing: 8) {
                clipCountBadge(
                    title: tr("רשתות", "Social"),
                    count: "\(socialCount)/3",
                    color: Theme.warning
                )
                clipCountBadge(
                    title: tr("סטורי", "Stories"),
                    count: "\(storyCount)/3",
                    color: Theme.accent
                )
                clipCountBadge(
                    title: tr("מוכנים", "Rendered"),
                    count: "\(renderedCount)/6",
                    color: Theme.success
                )
            }

            if !edit.clips.isEmpty {
                VStack(spacing: 4) {
                    ForEach(edit.clips.prefix(3)) { clip in
                        let hasFile = session.resolvedClipURL(clip) != nil
                        HStack(spacing: 6) {
                            Circle()
                                .fill(clip.kind == "story" ? Theme.accent : Theme.warning)
                                .frame(width: 6, height: 6)
                            Text(clip.title.isEmpty ? clip.id : clip.title)
                                .font(.caption2)
                                .lineLimit(1)
                            Spacer()
                            Text("\(clip.score)")
                                .font(.system(size: 10, weight: .bold).monospacedDigit())
                                .foregroundStyle(.secondary)
                            if hasFile {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Theme.success)
                            }
                        }
                    }
                    if edit.clips.count > 3 {
                        Text(tr("+ עוד \(edit.clips.count - 3) באולפן הקסם", "+ \(edit.clips.count - 3) more in Magic Studio"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
                .background(Theme.well, in: RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 6) {
                Button {
                    saveAndRun("ai_clips", provider: activeProvider)
                } label: {
                    Label(tr("בחר 3+3 קליפים", "Pick 3+3 Clips"), systemImage: "film.stack")
                        .frame(maxWidth: .infinity)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .controlSize(.small)
                .disabled(engine.running)

                Button {
                    saveAndRun("render_clips", useEdit: true)
                } label: {
                    Label(tr("ייצא 6 קליפים", "Render All 6"), systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .controlSize(.small)
                .disabled(engine.running || edit.clips.isEmpty)
            }

            Button {
                state.showMagicStudio = true
            } label: {
                Label(tr("פתח אולפן קסם AI", "Open Magic Studio"), systemImage: "sparkles.tv.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.sr(.primary, size: .small))
            .controlSize(.small)
        }
    }

    private func clipCountBadge(title: String, count: String, color: Color) -> some View {
        VStack(spacing: 2) {
            Text(count)
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(color)
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(color.opacity(0.25), lineWidth: 0.5))
    }

    // MARK: Template & Stage Card

    private var templateAndStageCard: some View {
        card(tr("תבנית ובמה", "Templates & Stage")) {
            HStack {
                Text(tr("תבניות מוכנות ושמורות", "Built-in & Saved Presets"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    state.newPresetName = ""
                    state.showSavePreset.toggle()
                } label: {
                    Label(tr("שמור כתבנית", "Save Preset"), systemImage: "plus.rectangle.on.folder")
                        .font(.caption)
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .controlSize(.mini)
            }

            if state.showSavePreset {
                HStack(spacing: 6) {
                    TextField(tr("שם התבנית...", "Preset name..."), text: $state.newPresetName)
                        .srField()
                        .onSubmit(saveCurrentPreset)
                    Button(tr("שמור", "Save"), action: saveCurrentPreset)
                        .buttonStyle(.sr(.primary, size: .small))
                        .controlSize(.small)
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                ForEach(allPresets) { preset in
                    let active = edit.layout == preset.layout
                        && edit.stageTheme == preset.stageTheme
                        && edit.camShape == preset.camShape
                        && abs(edit.screenPadding - preset.screenPadding) < 0.005
                    Button {
                        edit.apply(preset: preset)
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: preset.icon)
                                .font(.callout)
                            Text(preset.displayName)
                                .font(.caption2)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .padding(.horizontal, 4)
                        .background(
                            active ? Theme.accent.opacity(0.28) : Theme.well,
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(active ? Theme.accent : Color.clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if !preset.isBuiltIn {
                            Button(role: .destructive) {
                                deleteCustomPreset(preset)
                            } label: {
                                Label(tr("מחק תבנית", "Delete Preset"), systemImage: "trash")
                            }
                        }
                    }
                }
            }

            Divider().opacity(0.4)

            // צבע רקע הבמה
            Text(tr("ערכת רקע לבמה", "Stage Backdrop Theme")).font(.caption)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(StageTheme.allCases) { theme in
                        let selected = edit.stageTheme == theme.rawValue
                        Button {
                            edit.stageTheme = theme.rawValue
                        } label: {
                            VStack(spacing: 3) {
                                Circle()
                                    .fill(LinearGradient(colors: theme.colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 26, height: 26)
                                    .overlay(
                                        Circle().stroke(selected ? Theme.accent : Theme.hairlineStrong, lineWidth: selected ? 2.5 : 1)
                                    )
                                Text(theme.label)
                                    .font(.system(size: 9, weight: selected ? .bold : .regular))
                                    .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // ריווח ופינות מסך
            HStack {
                Text(tr("ריווח מסגרת", "Screen Padding")).font(.caption)
                Spacer()
                Text("\(Int(edit.screenPadding * 100))%").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: $edit.screenPadding, in: 0.0...0.14)

            HStack {
                Text(tr("עיגול פינות", "Corner Radius")).font(.caption)
                Spacer()
                Text("\(Int(edit.screenRadius)) px").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: $edit.screenRadius, in: 0...44)

            if hasCam && (edit.layout == "loom" || edit.layout == "studio") {
                Picker(tr("צורת מצלמה", "Camera Shape"), selection: $edit.camShape) {
                    Text(tr("עיגול", "Circle")).tag("circle")
                    Text(tr("מרובע מעוגל", "Rounded")).tag("rounded")
                }
                .pickerStyle(.segmented)

                HStack {
                    Text(tr("גודל מצלמה", "Camera Size")).font(.caption)
                    Spacer()
                    Text("\(Int(edit.camSize * 100))%").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                Slider(value: $edit.camSize, in: 0.12...0.5)

                HStack {
                    Text(tr("מיקום", "Position")).font(.caption)
                    Spacer()
                    // Screen positions are physical (left/right of the video frame), not UI-direction relative.
                    HStack(spacing: 4) {
                        posButton("arrow.down.left", 0.14, 0.78, tr("שמאל למטה", "Bottom left"))
                        posButton("arrow.down", 0.5, 0.78, tr("אמצע למטה", "Bottom center"))
                        posButton("arrow.down.right", 0.86, 0.78, tr("ימין למטה", "Bottom right"))
                        posButton("arrow.up.right", 0.86, 0.22, tr("ימין למעלה", "Top right"))
                    }
                    .ltrIsland()
                }
            }

            Divider().opacity(0.4)

            HStack {
                Text(tr("קצב פריימים (FPS)", "Export FPS")).font(.caption)
                Spacer()
                Picker("", selection: $edit.fps) {
                    Text("30 FPS").tag(30)
                    Text("60 FPS").tag(60)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
                .accessibilityLabel(tr("קצב פריימים (FPS)", "Export FPS"))
            }

            Toggle(tr("כלול סאונד מערכת (מהמסך)", "Include system audio"), isOn: $edit.includeSystemAudio)
                .font(.callout)
        }
    }

    private func saveCurrentPreset() {
        let trimmed = state.newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? tr("תבנית אישית", "Custom Preset") : trimmed
        let preset = TemplatePreset(
            id: "custom-\(UUID().uuidString)",
            nameHe: title,
            nameEn: title,
            icon: "star.square.on.square",
            layout: edit.layout,
            stageTheme: edit.stageTheme,
            camShape: edit.camShape,
            camX: edit.camX,
            camY: edit.camY,
            camSize: edit.camSize,
            screenPadding: edit.screenPadding,
            screenRadius: edit.screenRadius,
            captionStyle: edit.captionStyle,
            isBuiltIn: false
        )
        customPresets.append(preset)
        TemplatePreset.saveCustom(customPresets)
        state.showSavePreset = false
        state.newPresetName = ""
    }

    private func deleteCustomPreset(_ preset: TemplatePreset) {
        customPresets.removeAll { $0.id == preset.id }
        TemplatePreset.saveCustom(customPresets)
    }

    // MARK: Presentation Animations Card

    private var animationsCard: some View {
        card(tr("אנימציות למצגת", "Presentation Animations")) {
            HStack {
                Text(tr("הוסף בזמן הנוכחי (\(L.ltr(timeString(preview.time))))", "Add at Playhead (\(timeString(preview.time)))"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    saveAndRun("ai_animate", provider: activeProvider)
                } label: {
                    Label(tr("הצע עם AI", "AI Suggest"), systemImage: "sparkles")
                        .font(.caption2)
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .controlSize(.mini)
                .disabled(engine.running)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 6)], spacing: 6) {
                addAnimButton("lower_third", "person.text.rectangle", tr("כותרת שם", "Lower Third"))
                addAnimButton("callout", "lightbulb.fill", tr("הדגשה", "Callout"))
                addAnimButton("chapter", "bookmark.square.fill", tr("פרק", "Chapter"))
                addAnimButton("zoom", "plus.magnifyingglass", tr("זום מצגת", "Slide Zoom"))
                addAnimButton("emoji_pop", "sparkles", tr("פופ אייקון", "Pop Badge"))
            }

            if edit.animations.isEmpty {
                Text(tr("עדיין אין אנימציות. הוסף ידנית או לחץ על \"הצע אנימציות למצגת\" למטה.",
                        "No animations yet. Add manually at the playhead or click AI Suggest."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 8) {
                    ForEach(edit.animations) { anim in
                        if let binding = bindingForAnimation(anim.id) {
                            animationItemRow(binding)
                        }
                    }
                }
            }
        }
    }

    private func addAnimButton(_ type: String, _ icon: String, _ label: String) -> some View {
        Button {
            addAnimation(type: type)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.caption2)
                Text(label).font(.caption2.weight(.medium)).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 6)
            .background(Theme.surfaceHover, in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
    }

    private func addAnimation(type: String) {
        let defaultTitle: String
        let defaultSub: String?
        let defaultPos: String
        let defaultAccent: String
        let defaultDuration: Double

        switch type {
        case "lower_third":
            defaultTitle = tr("הדובר", "Presenter Name")
            defaultSub = tr("תפקיד / נושא", "Role or Topic")
            defaultPos = "bl"
            defaultAccent = "#0A84FF"
            defaultDuration = 4.0
        case "chapter":
            defaultTitle = tr("פרק חדש", "New Chapter")
            defaultSub = tr("נקודת מפתח במצגת", "Key section")
            defaultPos = "tl"
            defaultAccent = "#BF5AF2"
            defaultDuration = 3.5
        case "zoom":
            defaultTitle = tr("זום על פרט במצגת", "Slide Focus Zoom")
            defaultSub = nil
            defaultPos = "center"
            defaultAccent = "#30D158"
            defaultDuration = 3.0
        case "emoji_pop":
            defaultTitle = "🔥 " + tr("טיפ חשוב!", "Pro Tip!")
            defaultSub = nil
            defaultPos = "tr"
            defaultAccent = "#FF9F0A"
            defaultDuration = 2.5
        default:
            defaultTitle = tr("תובנה מרכזית", "Key Takeaway")
            defaultSub = tr("הסבר קצר", "Short highlight")
            defaultPos = "br"
            defaultAccent = "#FF3B30"
            defaultDuration = 3.5
        }

        let item = OverlayAnimation(
            id: UUID().uuidString,
            type: type,
            start: preview.time,
            duration: defaultDuration,
            title: defaultTitle,
            subtitle: defaultSub,
            position: defaultPos,
            accent: defaultAccent,
            zoomX: 0.5,
            zoomY: 0.5,
            zoomScale: 1.20,
            source: nil
        )
        edit.animations.append(item)
        edit.animations.sort { $0.start < $1.start }
        state.expandedAnimationID = item.id
    }

    private func bindingForAnimation(_ id: String) -> Binding<OverlayAnimation>? {
        guard edit.animations.contains(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { edit.animations.first(where: { $0.id == id }) ?? OverlayAnimation(id: id) },
            set: { updated in
                if let idx = edit.animations.firstIndex(where: { $0.id == id }) {
                    edit.animations[idx] = updated
                }
            }
        )
    }

    private func animationItemRow(_ binding: Binding<OverlayAnimation>) -> some View {
        let anim = binding.wrappedValue
        let isExpanded = state.expandedAnimationID == anim.id
        let accentColor = Color(hex: anim.accent)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(accentColor)
                    .frame(width: 8, height: 8)

                Button(timeString(anim.start)) {
                    preview.seek(anim.start)
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .controlSize(.mini)
                .font(.caption2.monospacedDigit())

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        state.expandedAnimationID = isExpanded ? nil : anim.id
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(anim.title.isEmpty ? OverlayAnimation.typeLabel(anim.type) : anim.title)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Text("\(OverlayAnimation.typeLabel(anim.type)) · \(String(format: "%.1fs", anim.duration))")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if anim.source == "ai" {
                    Text("AI")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .foregroundStyle(Theme.accent)
                        .background(Theme.accentSoft, in: Capsule())
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        state.expandedAnimationID = isExpanded ? nil : anim.id
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? tr("כווץ", "Collapse") : tr("הרחב", "Expand"))

                Button {
                    edit.animations.removeAll { $0.id == anim.id }
                    if state.expandedAnimationID == anim.id { state.expandedAnimationID = nil }
                } label: {
                    Image(systemName: "trash")
                        .font(.caption2)
                        .foregroundStyle(Theme.danger)
                }
                .buttonStyle(.plain)
                .help(tr("מחק אנימציה", "Delete animation"))
                .accessibilityLabel(tr("מחק אנימציה", "Delete animation"))
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(tr("כותרת", "Title"), text: binding.title)
                        .srField()
                        .font(.caption)

                    if anim.type != "zoom" && anim.type != "emoji_pop" {
                        TextField(
                            tr("תת-כותרת (אופציונלי)", "Subtitle (optional)"),
                            text: Binding(
                                get: { binding.wrappedValue.subtitle ?? "" },
                                set: { binding.wrappedValue.subtitle = $0.isEmpty ? nil : $0 }
                            )
                        )
                        .srField()
                        .font(.caption)
                    }

                    HStack {
                        Text(tr("משך", "Duration")).font(.caption2).foregroundStyle(.secondary)
                        Slider(value: binding.duration, in: 1.0...12.0, step: 0.5)
                        Text("\(String(format: "%.1f", anim.duration))s")
                            .font(.caption2.monospacedDigit())
                            .frame(minWidth: 34, alignment: .trailing)
                    }

                    if anim.type == "zoom" {
                        HStack {
                            Text(tr("זום", "Zoom")).font(.caption2).foregroundStyle(.secondary)
                            Slider(value: binding.zoomScale, in: 1.05...1.60, step: 0.05)
                            Text("\(String(format: "%.2fx", anim.zoomScale))")
                                .font(.caption2.monospacedDigit())
                                .frame(minWidth: 38, alignment: .trailing)
                        }
                        HStack {
                            Text(tr("מוקד X/Y", "Focus X/Y")).font(.caption2).foregroundStyle(.secondary)
                            Slider(value: binding.zoomX, in: 0.1...0.9)
                            Slider(value: binding.zoomY, in: 0.1...0.9)
                        }
                    } else {
                        HStack {
                            Text(tr("מיקום", "Position")).font(.caption2).foregroundStyle(.secondary)
                            Picker("", selection: binding.position) {
                                Text("↙").tag("bl")
                                Text("↘").tag("br")
                                Text("↖").tag("tl")
                                Text("↗").tag("tr")
                                Text("◎").tag("center")
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .ltrIsland()
                            .accessibilityLabel(tr("מיקום", "Position"))
                        }

                        HStack(spacing: 6) {
                            Text(tr("צבע", "Accent")).font(.caption2).foregroundStyle(.secondary)
                            ForEach(["#FF3B30", "#0A84FF", "#30D158", "#BF5AF2", "#FF9F0A", "#FFD60A"], id: \.self) { hex in
                                Button {
                                    binding.wrappedValue.accent = hex
                                } label: {
                                    Circle()
                                        .fill(Color(hex: hex))
                                        .frame(width: 16, height: 16)
                                        .overlay(
                                            Circle().stroke(.white, lineWidth: anim.accent == hex ? 2 : 0)
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(tr("צבע \(hex)", "Color \(hex)"))
                            }
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(8)
        .background(Theme.well, in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: Background Card (Upgraded)

    private var backgroundCard: some View {
        card(tr("רקע מאחוריך במצלמה", "Camera Background")) {
            if session.meta?.backgroundAppliedLive == true {
                Text(tr("כבר הוקלט עם רקע חי. בחירה כאן תחליף אותו מחדש בייצוא.",
                        "Live background already recorded. Selecting an option here re-processes on export."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                ForEach(BackgroundMode.allCases) { mode in
                    let active = edit.background == mode.rawValue
                    Button {
                        edit.background = mode.rawValue
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: mode.icon).font(.caption2)
                            Text(mode.label).font(.caption2.weight(.medium)).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 6)
                        .background(
                            active ? Theme.accent.opacity(0.28) : Theme.well,
                            in: RoundedRectangle(cornerRadius: 7)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            if edit.background == BackgroundMode.blur.rawValue {
                HStack {
                    Text(tr("טשטוש", "Blur")).font(.caption)
                    Slider(value: $edit.backgroundBlur, in: 0.15...1.0)
                    Text("\(Int(edit.backgroundBlur * 100))%").font(.caption2.monospacedDigit())
                }
            }

            if edit.background == BackgroundMode.gradient.rawValue {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(GradientSwatches.all, id: \.id) { swatch in
                            let selected = edit.backgroundPreset == swatch.id
                            Button {
                                edit.backgroundPreset = swatch.id
                            } label: {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(LinearGradient(colors: swatch.colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                                        .frame(width: 14, height: 14)
                                    Text(swatch.label).font(.caption2)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(selected ? Theme.surfacePressed : Theme.well, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if edit.background == BackgroundMode.image.rawValue {
                HStack {
                    Button(
                        edit.backgroundImage == nil
                            ? tr("בחר תמונת רקע", "Choose background image")
                            : URL(fileURLWithPath: edit.backgroundImage!).lastPathComponent
                    ) {
                        if let p = pickFile([.image]) { edit.backgroundImage = p }
                    }
                    if edit.backgroundImage != nil {
                        Button { edit.backgroundImage = nil } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .buttonStyle(.borderless)
                        .help(tr("הסר", "Remove"))
                        .accessibilityLabel(tr("הסר תמונת רקע", "Remove background image"))
                    }
                }
            }

            if edit.background != "none" {
                Text(tr("מעובד מקומית עם Apple Vision בעת הייצוא", "Processed locally with Apple Vision on export"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Logo, Intro & Outro Card

    private var brandingIntroOutroCard: some View {
        card(tr("מיתוג, פתיח וסיום", "Logo, Intro & Outro")) {
            HStack {
                Button(
                    edit.logo == nil
                        ? tr("הוסף לוגו (PNG שקוף)", "Add logo (transparent PNG)")
                        : URL(fileURLWithPath: edit.logo!).lastPathComponent
                ) {
                    if let p = pickFile([.png, .image]) { edit.logo = p }
                }
                if edit.logo != nil {
                    Button { edit.logo = nil } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless)
                        .help(tr("הסר", "Remove"))
                        .accessibilityLabel(tr("הסר לוגו", "Remove logo"))
                }
            }

            if edit.logo != nil {
                Picker(tr("פינה", "Corner"), selection: $edit.logoPos) {
                    Text("↖").tag("tl"); Text("↗").tag("tr"); Text("↙").tag("bl"); Text("↘").tag("br")
                }
                .pickerStyle(.segmented)
                .ltrIsland()
                Text(tr("גודל לוגו", "Logo size")).font(.caption)
                Slider(value: $edit.logoSize, in: 0.05...0.3)
                Text(tr("שקיפות", "Opacity")).font(.caption)
                Slider(value: $edit.logoOpacity, in: 0.2...1.0)
            }

            Divider().opacity(0.4)

            HStack {
                Button {
                    if let p = pickFile([.movie, .mpeg4Movie, .quickTimeMovie]) { edit.intro = p }
                } label: {
                    Label(
                        edit.intro == nil
                            ? tr("בחר סרטון פתיח (Intro)", "Choose Intro Video")
                            : tr("פתיח: ", "Intro: ") + L.ltr(URL(fileURLWithPath: edit.intro!).lastPathComponent),
                        systemImage: "film.stack"
                    )
                }
                Spacer()
                if edit.intro != nil {
                    Button { edit.intro = nil } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless)
                        .help(tr("הסר", "Remove"))
                        .accessibilityLabel(tr("הסר פתיח", "Remove intro"))
                }
            }

            HStack {
                Button {
                    if let p = pickFile([.movie, .mpeg4Movie, .quickTimeMovie]) { edit.outro = p }
                } label: {
                    Label(
                        edit.outro == nil
                            ? tr("בחר סרטון סיום (Outro)", "Choose Outro Video")
                            : tr("סיום: ", "Outro: ") + L.ltr(URL(fileURLWithPath: edit.outro!).lastPathComponent),
                        systemImage: "film.stack"
                    )
                }
                Spacer()
                if edit.outro != nil {
                    Button { edit.outro = nil } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless)
                        .help(tr("הסר", "Remove"))
                        .accessibilityLabel(tr("הסר סיום", "Remove outro"))
                }
            }
        }
    }

    // MARK: Captions Card

    private var captionsCard: some View {
        card(tr("כתוביות", "Captions")) {
            Toggle(tr("לצרוב כתוביות", "Burn in captions"), isOn: $edit.captions)
            Picker(tr("סגנון", "Style"), selection: $edit.captionStyle) {
                Text(tr("גרפיטי", "Graffiti")).tag("graffiti")
                Text(tr("קופסה", "Box")).tag("box")
                Text(tr("נקי", "Clean")).tag("clean")
            }
            .pickerStyle(.segmented)
            Picker(tr("שפת דיבור", "Spoken language"), selection: $edit.lang) {
                Text("עברית").tag("he")
                Text("English").tag("en")
            }
            .pickerStyle(.segmented)
        }
    }

    // MARK: Audio & Editing Card

    private var audioAndEditingCard: some View {
        card(tr("סאונד ועריכה", "Audio & Editing")) {
            Toggle(tr("סאונד פודקאסט אולפני", "Studio podcast sound"), isOn: $edit.enhance)
            Toggle(tr("הסרת שתיקות ארוכות", "Remove long silences"), isOn: $edit.removeSilence)
            Toggle(tr("מוזיקת פתיחה וסיום חלשה (6 שניות)", "Soft intro & outro music (6s)"), isOn: $edit.musicBed)
            Toggle(tr("ניקוי אוטומטי של AI בכל ייצוא", "AI auto clean on every export"), isOn: $edit.claudeAuto)
            if edit.trimStart > 0 {
                Text(tr("השקט בהתחלה נחתך: \(String(format: "%.1f", edit.trimStart)) שניות",
                        "Leading silence trimmed: \(String(format: "%.1f", edit.trimStart))s"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Actions, Status & Ready Video

    private var actionsCard: some View {
        card(tr("פעולות", "Actions")) {
            oneClickButton

            HStack {
                Button(tr("נקה סאונד", "Clean audio")) {
                    engine.run("enhance", session: session)
                }
                Button(tr("תמלל", "Transcribe")) {
                    saveAndRun("transcribe")
                }
                // Export runs the whole pipeline (clean audio, transcribe, cut, AI clean-up, captions, render).
                Button(tr("ייצא", "Export")) {
                    if aiAuth.status(for: activeProvider).authenticated { edit.claudeAuto = true }
                    saveAndRun("all", useEdit: true, provider: activeProvider)
                }
            }
            .frame(maxWidth: .infinity)
            .disabled(engine.running)
        }
    }

    @ViewBuilder
    private var statusAndLogCard: some View {
        if engine.running || !engine.log.isEmpty {
            card(tr("מצב", "Status")) {
                HStack {
                    if engine.running { ProgressView().controlSize(.small) }
                    Text(engine.step).font(.callout)
                    Spacer()
                    if engine.running, let eta = engine.etaSeconds {
                        Text(tr("נותרו ~\(durationLabel(eta))", "~\(durationLabel(eta)) left"))
                            .font(.caption.monospacedDigit())
                    }
                    if engine.running {
                        Button(tr("עצור", "Stop")) { engine.cancel() }
                            .buttonStyle(.sr(.destructive, size: .small))
                            .controlSize(.mini)
                    }
                    Button(state.showLog ? tr("הסתר", "Hide") : tr("לוג", "Log")) { state.showLog.toggle() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                if engine.running { ProgressView(value: engine.progress) }
                if state.showLog || !engine.lastOK {
                    ScrollView {
                        Text(engine.log.suffix(80).joined(separator: "\n"))
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 150)
                    .padding(6)
                    .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                    .environment(\.layoutDirection, .leftToRight)
                }
            }
        }
    }

    @ViewBuilder
    private var readyVideoCard: some View {
        if session.has("final.mp4") && !engine.running {
            card(tr("סרטון מוכן", "Video ready")) {
                Button {
                    NSWorkspace.shared.open(session.file("final.mp4"))
                } label: {
                    Label(tr("פתח סרטון", "Open video"), systemImage: "play.rectangle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.sr(.primary, size: .small))

                Button(tr("הצג בפיינדר", "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([session.file("final.mp4")])
                }
            }
        }
    }

    @ViewBuilder
    private var readyAudioCard: some View {
        if session.has("podcast.mp3") && !engine.running {
            card(tr("פודקאסט MP3 מוכן", "Podcast MP3 ready")) {
                HStack(spacing: Theme.Space.sm) {
                    Image(systemName: "waveform").foregroundStyle(Theme.accent)
                    Text("podcast.mp3").font(Theme.Typo.bodyMedium).lineLimit(1)
                    Spacer(minLength: 0)
                    ShareButton(url: session.file("podcast.mp3"))
                    Button(tr("הצג בפיינדר", "Reveal")) { ShareActions.reveal(session.file("podcast.mp3")) }
                        .buttonStyle(.sr(.secondary, size: .small))
                }
            }
        }
    }

    // MARK: - Helpers

    private func posButton(_ icon: String, _ x: Double, _ y: Double, _ label: String) -> some View {
        Button { edit.camX = x; edit.camY = y } label: { Image(systemName: icon) }
            .buttonStyle(.sr(.secondary, size: .small))
            .controlSize(.small)
            .help(label)
            .accessibilityLabel(label)
    }

    private func pickFile(_ types: [UTType]) -> String? {
        let p = NSOpenPanel()
        p.allowedContentTypes = types
        p.allowsMultipleSelection = false
        return p.runModal() == .OK ? p.url?.path : nil
    }

    private func card<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        SRCard(title) { content() }
    }
}

struct StageMonitorView: View {
    @ObservedObject var preview: PreviewModel
    @Binding var edit: EditState
    let segments: [Segment]
    let hasCam: Bool
    let hasScreen: Bool
    var layoutOverride: String? = nil
    var aspectOverride: CGFloat? = nil

    private var effectiveLayout: String {
        let base = layoutOverride ?? edit.layout
        return hasScreen ? base : "podcast"
    }

    private var stageAspect: CGFloat {
        if let aspectOverride { return aspectOverride }
        return effectiveLayout == "split" ? 9.0 / 16.0 : 16.0 / 9.0
    }

    private var activeZoom: (scale: CGFloat, anchor: UnitPoint)? {
        guard let z = edit.animations.first(where: {
            $0.type == "zoom" && $0.source != "ai" && preview.time >= $0.start && preview.time <= $0.end
        }) else { return nil }
        let fade = min(0.35, z.duration * 0.25)
        let elapsed = preview.time - z.start
        let remaining = z.end - preview.time
        let tIn = fade > 0 ? min(1.0, elapsed / fade) : 1.0
        let tOut = fade > 0 ? min(1.0, remaining / fade) : 1.0
        let factor = min(tIn, tOut)
        let scale = 1.0 + (max(1.0, z.zoomScale) - 1.0) * factor
        return (CGFloat(scale), UnitPoint(x: z.zoomX, y: z.zoomY))
    }

    private var activeVisualAnimations: [OverlayAnimation] {
        edit.animations.filter {
            $0.type != "zoom" && preview.time >= $0.start && preview.time <= $0.end
        }
    }

    private var currentCaption: String? {
        guard let s = segments.first(where: { preview.time >= $0.start && preview.time < $0.end }) else { return nil }
        let isCut = edit.cuts.contains { $0.accepted && $0.start <= s.start + 0.05 && $0.end >= s.end - 0.05 }
        return isCut ? nil : s.text
    }

    var body: some View {
        GeometryReader { geo in
            let size = fit(stageAspect, in: geo.size)
            stageContent(size)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous).strokeBorder(Theme.hairlineStrong, lineWidth: 0.5))
                .frame(width: geo.size.width, height: geo.size.height)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    @ViewBuilder
    private func stageContent(_ size: CGSize) -> some View {
        let theme = StageTheme(rawValue: edit.stageTheme) ?? .midnight
        let scale = max(0.2, size.height / 1080.0)
        let pad = edit.screenPadding * min(size.width, size.height)
        let radius = edit.screenRadius * scale
        let zoom = activeZoom

        ZStack(alignment: .topLeading) {
            LinearGradient(colors: theme.colors, startPoint: .topLeading, endPoint: .bottomTrailing)

            ZStack {
                switch effectiveLayout {
                case "podcast":
                    if hasCam {
                        PlayerView(player: preview.cam, fill: true)
                            .clipShape(RoundedRectangle(cornerRadius: radius))
                            .padding(pad)
                    } else {
                        PlayerView(player: preview.main)
                    }

                case "split":
                    VStack(spacing: 0) {
                        screenPlayer(cornerRadius: radius * 0.6)
                            .padding(pad * 0.5)
                            .frame(height: size.height / 2)
                        if hasCam {
                            PlayerView(player: preview.cam, fill: true)
                                .clipShape(RoundedRectangle(cornerRadius: radius * 0.6))
                                .padding(pad * 0.5)
                                .frame(height: size.height / 2)
                        }
                    }

                case "side":
                    HStack(spacing: max(0, pad * 0.5)) {
                        screenPlayer(cornerRadius: radius)
                            .frame(width: hasCam ? (size.width - pad * 2.5) / 2 : size.width - pad * 2)
                        if hasCam {
                            PlayerView(player: preview.cam, fill: true)
                                .clipShape(RoundedRectangle(cornerRadius: radius))
                                .frame(width: (size.width - pad * 2.5) / 2)
                        }
                    }
                    .padding(pad)

                case "present":
                    HStack(spacing: max(8, pad * 0.8)) {
                        screenPlayer(cornerRadius: max(8, radius))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if hasCam {
                            PlayerView(player: preview.cam, fill: true)
                                .clipShape(RoundedRectangle(cornerRadius: max(8, radius)))
                                .overlay(
                                    RoundedRectangle(cornerRadius: max(8, radius))
                                        .stroke(.white.opacity(0.18), lineWidth: 1.5)
                                )
                                .frame(width: size.width * 0.29)
                        }
                    }
                    .padding(max(10, pad))

                case "screen":
                    screenPlayer(cornerRadius: radius)
                        .padding(pad)

                default:
                    screenPlayer(cornerRadius: radius)
                        .padding(pad)

                    if hasCam {
                        let d = edit.camSize * size.height
                        let camCorner = edit.camShape == "rounded" ? d * 0.18 : d / 2
                        PlayerView(player: preview.cam, fill: true)
                            .frame(width: d, height: d)
                            .clipShape(RoundedRectangle(cornerRadius: camCorner))
                            .overlay(
                                RoundedRectangle(cornerRadius: camCorner)
                                    .stroke(.white.opacity(0.92), lineWidth: 3)
                            )
                            .shadow(color: .black.opacity(0.5), radius: 10)
                            .position(x: edit.camX * size.width, y: edit.camY * size.height)
                            .gesture(
                                DragGesture(coordinateSpace: .named("stage")).onChanged { v in
                                    edit.camX = min(max(v.location.x / size.width, 0.05), 0.95)
                                    edit.camY = min(max(v.location.y / size.height, 0.05), 0.95)
                                }
                            )
                            .help(tr("גרור את הבועה", "Drag the camera"))
                    }
                }
            }
            .scaleEffect(zoom?.scale ?? 1.0, anchor: zoom?.anchor ?? .center)
            .animation(.easeInOut(duration: 0.25), value: zoom?.scale ?? 1.0)

            ForEach(activeVisualAnimations) { anim in
                AnimationOverlayPreview(animation: anim, stageSize: size, scale: scale, lang: edit.lang)
                    .allowsHitTesting(false)
            }

            if let path = edit.logo, let img = NSImage(contentsOfFile: path) {
                logoView(img, size)
            }

            if edit.captions, let text = currentCaption {
                CaptionPreview(text: text, style: edit.captionStyle, scale: scale, lang: edit.lang)
                    .frame(width: size.width * 0.9)
                    .position(x: size.width / 2, y: size.height * (effectiveLayout == "split" ? 0.86 : 0.88))
                    .allowsHitTesting(false)
            }
        }
        .coordinateSpace(name: "stage")
    }

    private func screenPlayer(cornerRadius: CGFloat) -> some View {
        PlayerView(player: preview.main)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .shadow(color: .black.opacity(cornerRadius > 0 ? 0.45 : 0), radius: 12)
    }

    private func logoView(_ img: NSImage, _ size: CGSize) -> some View {
        let h = edit.logoSize * size.height
        let w = img.size.height > 0 ? h * img.size.width / img.size.height : h
        let m = 0.035 * size.height
        let x = edit.logoPos.hasSuffix("l") ? m + w / 2 : size.width - m - w / 2
        let y = edit.logoPos.hasPrefix("t") ? m + h / 2 : size.height - m - h / 2
        return Image(nsImage: img)
            .resizable()
            .frame(width: w, height: h)
            .opacity(edit.logoOpacity)
            .position(x: x, y: y)
            .allowsHitTesting(false)
    }

    private func fit(_ aspect: CGFloat, in s: CGSize) -> CGSize {
        guard s.width > 0, s.height > 0 else { return .zero }
        let w = min(s.width, s.height * aspect)
        return CGSize(width: w, height: w / aspect)
    }
}

// MARK: - תצוגה חיה של אנימציות מצגת על הבמה

struct AnimationOverlayPreview: View {
    let animation: OverlayAnimation
    let stageSize: CGSize
    let scale: CGFloat
    /// Spoken language of the clip ("he" / "en"): decides the direction of the banner content,
    /// independent of the UI language. The banner's screen position stays physical (left/right).
    var lang: String = "he"

    var body: some View {
        let accent = Color(hex: animation.accent)
        let pad = 28 * scale

        contentView(accent: accent)
            .environment(\.layoutDirection, L.direction(for: lang))
            .frame(maxWidth: stageSize.width * 0.65, alignment: alignmentForPosition)
            .padding(pad)
            .frame(width: stageSize.width, height: stageSize.height, alignment: alignmentForPosition)
    }

    private var alignmentForPosition: Alignment {
        switch animation.position {
        case "tl": return .topLeading
        case "tr": return .topTrailing
        case "br": return .bottomTrailing
        case "center": return .center
        default: return .bottomLeading
        }
    }

    @ViewBuilder
    private func contentView(accent: Color) -> some View {
        switch animation.type {
        case "lower_third":
            HStack(spacing: 12 * scale) {
                RoundedRectangle(cornerRadius: 3 * scale)
                    .fill(accent)
                    .frame(width: 7 * scale, height: 54 * scale)
                VStack(alignment: .leading, spacing: 2 * scale) {
                    Text(animation.title)
                        .font(.system(size: 32 * scale, weight: .bold))
                        .foregroundStyle(.white)
                    if let sub = animation.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.system(size: 21 * scale, weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
            }
            .padding(.horizontal, 20 * scale)
            .padding(.vertical, 12 * scale)
            .background(.black.opacity(0.74), in: RoundedRectangle(cornerRadius: 14 * scale))
            .overlay(RoundedRectangle(cornerRadius: 14 * scale).stroke(accent.opacity(0.6), lineWidth: 1.5 * scale))
            .shadow(radius: 10 * scale)

        case "chapter":
            VStack(alignment: .leading, spacing: 4 * scale) {
                Text(lang == "en" ? "CHAPTER" : "פרק")
                    .font(.system(size: 16 * scale, weight: .heavy))
                    .padding(.horizontal, 10 * scale)
                    .padding(.vertical, 3 * scale)
                    .background(accent, in: Capsule())
                    .foregroundStyle(.white)
                Text(animation.title)
                    .font(.system(size: 36 * scale, weight: .heavy))
                    .foregroundStyle(.white)
                if let sub = animation.subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 20 * scale))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .padding(18 * scale)
            .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 16 * scale))
            .overlay(RoundedRectangle(cornerRadius: 16 * scale).stroke(accent.opacity(0.75), lineWidth: 2 * scale))
            .shadow(radius: 12 * scale)

        case "emoji_pop":
            Text(animation.title)
                .font(.system(size: 34 * scale, weight: .heavy))
                .foregroundStyle(.white)
                .padding(.horizontal, 22 * scale)
                .padding(.vertical, 12 * scale)
                .background(accent.opacity(0.88), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.45), lineWidth: 2 * scale))
                .shadow(color: accent.opacity(0.5), radius: 14 * scale)

        default:
            // "callout"
            HStack(alignment: .top, spacing: 10 * scale) {
                Image(systemName: "sparkles")
                    .font(.system(size: 26 * scale, weight: .bold))
                    .foregroundStyle(accent)
                VStack(alignment: .leading, spacing: 3 * scale) {
                    Text(animation.title)
                        .font(.system(size: 28 * scale, weight: .bold))
                        .foregroundStyle(.white)
                    if let sub = animation.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.system(size: 20 * scale))
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
            }
            .padding(.horizontal, 18 * scale)
            .padding(.vertical, 14 * scale)
            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 14 * scale))
            .overlay(RoundedRectangle(cornerRadius: 14 * scale).stroke(accent, lineWidth: 2 * scale))
            .shadow(radius: 10 * scale)
        }
    }
}

// MARK: - תצוגת כתוביות

struct CaptionPreview: View {
    let text: String
    let style: String
    let scale: CGFloat
    var lang: String = "he"

    var body: some View {
        let t = Text(text)
            .font(.system(size: 56 * scale, weight: .heavy))
            .multilineTextAlignment(.center)
            .environment(\.layoutDirection, L.direction(for: lang))
        switch style {
        case "graffiti":
            t.foregroundStyle(.black)
                .padding(.horizontal, 16 * scale)
                .padding(.vertical, 6 * scale)
                .background(Color(red: 1, green: 0.9, blue: 0))
                .rotationEffect(.degrees(-1.5))
        case "box":
            t.foregroundStyle(.white)
                .padding(.horizontal, 16 * scale)
                .padding(.vertical, 6 * scale)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8 * scale))
        default:
            t.foregroundStyle(.white)
                .shadow(color: .black, radius: 1, x: 2, y: 2)
                .shadow(color: .black, radius: 3)
        }
    }
}

// MARK: - ציר זמן

struct TimelineBar: View {
    let duration: Double
    let time: Double
    let edit: EditState
    let segments: [Segment]
    let markers: [Marker]
    let markIn: Double?
    var clips: [SocialClip] = []
    var thumbs: [CGImage] = []
    var peaks: [Float] = []
    let onSeek: (Double) -> Void

    private let labelW: CGFloat = 74
    private let rulerH: CGFloat = 16
    private let gap: CGFloat = 3
    // Track heights, top to bottom: video, audio, captions, cuts, clips, animations.
    private let rows: [CGFloat] = [34, 30, 20, 20, 20, 20]
    private let trackBg = Color(white: 0.115)
    private let audioGreen = Color(red: 0.30, green: 0.78, blue: 0.47)
    private let playhead = Color(red: 0.96, green: 0.27, blue: 0.27)

    private var totalH: CGFloat { rulerH + rows.reduce(0, +) + gap * CGFloat(rows.count) + 2 }
    private func rowY(_ i: Int) -> CGFloat { rulerH + rows.prefix(i).reduce(0, +) + gap * CGFloat(i) + 1 }

    private func clock(_ t: Double) -> String {
        let n = Int(max(0, t).rounded())
        return String(format: "%d:%02d", n / 60, n % 60)
    }

    private func isAI(_ source: String?) -> Bool {
        (source ?? "").hasPrefix("claude") || (source ?? "").hasPrefix("ai")
    }

    private func legendItem(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(text).font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
        }
    }

    private func clipLabel(_ c: SocialClip) -> String {
        let n = c.id.split(separator: "_").last.map(String.init) ?? ""
        return (c.kind == "story" ? tr("סטורי", "Story") : tr("ריל", "Reel")) + " " + n
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { g in
                let area = max(1, g.size.width - labelW)
                let x: (Double) -> CGFloat = { t in
                    labelW + (duration > 0 ? CGFloat(min(max(t, 0), duration) / duration) * area : 0)
                }
                let step: Double = [1, 2, 5, 10, 15, 30, 60, 120, 300].first {
                    duration > 0 && CGFloat($0 / duration) * area >= 56
                } ?? 300
                let names = [tr("וידאו", "Video"), tr("סאונד", "Audio"), tr("כתוביות", "Captions"),
                             tr("חיתוכים", "Cuts"), tr("קליפים", "Clips"), tr("אנימציות", "Anim.")]
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous).fill(Color(white: 0.07))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.5))

                    // Track lanes and names
                    ForEach(0..<rows.count, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 2).fill(trackBg)
                            .frame(width: area, height: rows[i]).offset(x: labelW, y: rowY(i))
                        Text(names[i]).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.textSecondary)
                            .frame(width: labelW - 8, height: rows[i], alignment: .leading)
                            .offset(x: 8, y: rowY(i))
                    }

                    // Ruler
                    ForEach(Array(stride(from: 0.0, through: max(duration, 0), by: step)), id: \.self) { t in
                        Rectangle().fill(Color.white.opacity(0.06)).frame(width: 0.5, height: totalH - rulerH).offset(x: x(t), y: rulerH)
                        Text(clock(t)).font(.system(size: 9).monospacedDigit())
                            .foregroundStyle(Theme.textTertiary).offset(x: x(t) + 3, y: 2)
                    }

                    // V1: filmstrip
                    if !thumbs.isEmpty {
                        let tw = area / CGFloat(thumbs.count)
                        ForEach(Array(thumbs.enumerated()), id: \.offset) { idx, img in
                            Image(decorative: img, scale: 1)
                                .resizable().aspectRatio(contentMode: .fill)
                                .frame(width: tw, height: rows[0]).clipped()
                                .offset(x: labelW + CGFloat(idx) * tw, y: rowY(0))
                        }
                        RoundedRectangle(cornerRadius: 2).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                            .frame(width: area, height: rows[0]).offset(x: labelW, y: rowY(0))
                    }

                    // A1: waveform (studio-leveled audio)
                    Canvas { ctx, size in
                        guard !peaks.isEmpty else { return }
                        let mid = size.height / 2
                        var path = Path()
                        for (i, peak) in peaks.enumerated() {
                            let px = CGFloat(i) / CGFloat(peaks.count) * size.width
                            let h = max(1, CGFloat(peak) * size.height * 0.92)
                            path.addRect(CGRect(x: px, y: mid - h / 2, width: max(0.8, size.width / CGFloat(peaks.count) - 0.2), height: h))
                        }
                        ctx.fill(path, with: .color(audioGreen))
                    }
                    .frame(width: area, height: rows[1]).offset(x: labelW, y: rowY(1))
                    .allowsHitTesting(false)

                    // Captions lane: transcript segments with their words
                    if segments.isEmpty {
                        Text(tr("אין תמלול עדיין. לחץ \"עשה הכל\" והוא יתמלל לבד.", "No transcript yet. Press \"Do everything\" and it transcribes by itself."))
                            .font(.system(size: 10)).foregroundStyle(Theme.textTertiary)
                            .offset(x: labelW + 6, y: rowY(2) + 3)
                    }
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, sg in
                        let w = max(2, x(sg.end) - x(sg.start))
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Theme.accent.opacity(0.55))
                            .overlay(alignment: .leading) {
                                if w > 44 {
                                    Text(sg.text).font(.system(size: 9)).lineLimit(1)
                                        .foregroundStyle(.white.opacity(0.92)).padding(.horizontal, 3)
                                        .environment(\.layoutDirection, .rightToLeft)
                                }
                            }
                            .frame(width: w, height: rows[2] - 2)
                            .offset(x: x(sg.start), y: rowY(2) + 1)
                            .help(sg.text)
                            .onTapGesture { onSeek(sg.start) }
                    }

                    // Cuts: red = manual/voice, orange = AI, dashed = rejected. Also shade them over audio.
                    ForEach(edit.cuts, id: \.self) { c in
                        let w = max(4, x(c.end) - x(c.start))
                        let ai = isAI(c.source)
                        if c.accepted {
                            Rectangle().fill((ai ? Theme.warning : Theme.danger).opacity(0.30))
                                .frame(width: w, height: rows[0] + rows[1] + gap).offset(x: x(c.start), y: rowY(0))
                                .allowsHitTesting(false)
                        }
                        Group {
                            if c.accepted {
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill((ai ? Theme.warning : Theme.danger).opacity(0.85))
                                    .overlay {
                                        if w > 30 { Text(ai ? "AI" : tr("ידני", "Manual")).font(.system(size: 9, weight: .bold)).foregroundStyle(.black.opacity(0.8)) }
                                    }
                            } else {
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .stroke(Color.gray.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                            }
                        }
                        .frame(width: w, height: rows[3] - 2).offset(x: x(c.start), y: rowY(3) + 1)
                        .help(c.accepted ? tr("נחתך", "Cut") : tr("חיתוך שנדחה", "Rejected cut"))
                        .onTapGesture { onSeek(c.start) }
                    }
                    ForEach(Array(markers.enumerated()), id: \.offset) { _, m in
                        Image(systemName: m.type == "cut_prev" ? "scissors" : "bookmark.fill")
                            .font(.system(size: 9)).foregroundStyle(Theme.warning)
                            .offset(x: x(m.time) - 5, y: rowY(3) + 5)
                    }

                    // Clips row: 3 Reels (purple) + 3 Stories (pink)
                    ForEach(clips) { c in
                        let w = max(8, x(c.end) - x(c.start))
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(c.kind == "story" ? Color(red: 0.93, green: 0.35, blue: 0.62) : Color(red: 0.60, green: 0.40, blue: 0.95))
                            .overlay { if w > 40 { Text(clipLabel(c)).font(.system(size: 9, weight: .semibold)).lineLimit(1).foregroundStyle(.white) } }
                            .frame(width: w, height: rows[4] - 2).offset(x: x(c.start), y: rowY(4) + 1)
                            .opacity(0.9)
                            .help("\(clipLabel(c)): \(c.title)")
                            .onTapGesture { onSeek(c.start) }
                    }

                    // Animations row
                    ForEach(edit.animations) { anim in
                        let w = max(8, x(anim.end) - x(anim.start))
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(anim.type == "zoom" ? Theme.info.opacity(0.85) : Theme.accent.opacity(0.9))
                            .overlay {
                                if w > 50 { Text(anim.title.isEmpty ? OverlayAnimation.typeLabel(anim.type) : anim.title)
                                    .font(.system(size: 9)).lineLimit(1).foregroundStyle(.white).padding(.horizontal, 3) }
                            }
                            .frame(width: w, height: rows[5] - 2).offset(x: x(anim.start), y: rowY(5) + 1)
                            .help("\(OverlayAnimation.typeLabel(anim.type)): \(anim.title)")
                            .onTapGesture { onSeek(anim.start) }
                    }

                    // Trimmed head/tail
                    Rectangle().fill(.black.opacity(0.55))
                        .frame(width: max(0, x(edit.trimStart) - labelW), height: totalH - rulerH).offset(x: labelW, y: rulerH)
                    if let e = edit.trimEnd {
                        Rectangle().fill(.black.opacity(0.55))
                            .frame(width: max(0, x(duration) - x(e)), height: totalH - rulerH).offset(x: x(e), y: rulerH)
                    }
                    if let m = markIn {
                        Rectangle().fill(Theme.warning).frame(width: 2, height: totalH - rulerH).offset(x: x(m), y: rulerH)
                    }

                    // Playhead across all tracks
                    ZStack(alignment: .top) {
                        Rectangle().fill(playhead).frame(width: 1.5, height: totalH)
                        Image(systemName: "arrowtriangle.down.fill").font(.system(size: 9)).foregroundStyle(playhead).offset(y: -1)
                    }
                    .frame(width: 11, height: totalH, alignment: .top)
                    .shadow(color: .black.opacity(0.5), radius: 2)
                    .offset(x: x(time) - 5.5)
                    .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    guard duration > 0 else { return }
                    onSeek(max(0, min(duration, Double((v.location.x - labelW) / area) * duration)))
                })
            }
            .frame(height: totalH)

            HStack(spacing: 12) {
                legendItem(audioGreen, tr("סאונד אולפן", "Studio audio"))
                legendItem(Theme.accent.opacity(0.55), tr("כתוביות (לחץ לקפוץ)", "Captions (click to jump)"))
                legendItem(Theme.warning.opacity(0.85), tr("חיתוך AI", "AI cut"))
                legendItem(Theme.danger.opacity(0.85), tr("חיתוך ידני", "Manual cut"))
                legendItem(Color(red: 0.60, green: 0.40, blue: 0.95), tr("ריל", "Reel"))
                legendItem(Color(red: 0.93, green: 0.35, blue: 0.62), tr("סטורי", "Story"))
                Spacer(minLength: 0)
            }
        }
        .padding(.top, 6)
        .environment(\.layoutDirection, .leftToRight)
    }
}

// MARK: - Hex Color Helper

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        guard Scanner(string: cleaned).scanHexInt64(&int), cleaned.count == 6 else {
            self = .red
            return
        }
        let r = Double((int >> 16) & 0xFF) / 255.0
        let g = Double((int >> 8) & 0xFF) / 255.0
        let b = Double(int & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
