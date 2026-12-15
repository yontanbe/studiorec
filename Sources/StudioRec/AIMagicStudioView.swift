import SwiftUI
import AVFoundation
import AppKit

// MARK: - Shared Helpers

extension RecSession {
    func resolvedClipURL(_ clip: SocialClip) -> URL? {
        guard let out = clip.outputFile, !out.isEmpty else { return nil }
        // Reject absolute paths and any traversal: clip outputs must stay inside the session folder.
        let parts = out.split(separator: "/", omittingEmptySubsequences: false)
        guard !out.hasPrefix("/"), !out.contains("\\"), !parts.contains(".."), !parts.contains(where: { $0.isEmpty }) else { return nil }
        let base = url.standardizedFileURL.path
        let u = file(out).standardizedFileURL
        guard u.path.hasPrefix(base + "/") else { return nil }
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
}

func premiereTimecode(_ t: Double) -> String {
    let total = max(0, Int(t.rounded(.down)))
    let hours = total / 3600
    let mins = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, mins, secs)
    }
    return String(format: "%02d:%02d", mins, secs)
}

/// "3.5s" in English, "3.5 שנ׳" in Hebrew (number isolated so it never reorders inside an RTL sentence).
func secondsLabel(_ v: Double, decimals: Int = 1) -> String {
    let n = String(format: "%.\(decimals)f", v)
    return L.isEnglish ? "\(n)s" : "\(L.ltr(n)) שנ׳"
}

func cutSourceDisplayName(_ source: String?) -> String {
    switch source {
    case nil: return tr("ידני", "Manual")
    case "ai-director": return tr("במאי AI", "AI Director")
    case "claude", "claude-auto": return "Claude"
    case "ai", "ai-auto": return "AI"
    case "voice": return tr("פקודה קולית", "Voice")
    case "marker": return tr("סימון פאנל", "Panel")
    default: return source ?? tr("ידני", "Manual")
    }
}

// MARK: - AI Magic Studio (Premiere Pro-Style NLE Window)

enum MagicInspectorTab: String, CaseIterable, Identifiable {
    case cuts
    case clips
    case chaptersAndAnimations

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cuts: return tr("חיתוכי AI", "AI Cuts")
        case .clips: return tr("3+3 קליפים", "3+3 Clips")
        case .chaptersAndAnimations: return tr("אנימציות ופרקים", "Chapters & Anim")
        }
    }
}

/// Magic Studio view state that must survive the language-switch rebuild of the editor
/// (owned by `EditorSessionState`, so the sheet reopens exactly where the user left it).
@MainActor
final class MagicStudioUIState: ObservableObject {
    @Published var inspectorTab: MagicInspectorTab = .cuts
    @Published var timelineZoom: Double = 1.0
    @Published var selectedClipID: String? = nil
    @Published var previewClipInVerticalMode = false
    @Published var expandedAnimationID: String? = nil
    @Published var newChapterTitle = ""
}

struct AIMagicStudioView: View {
    @ObservedObject var preview: PreviewModel
    @Binding var edit: EditState
    @Binding var segments: [Segment]
    let session: RecSession
    @ObservedObject var ui: MagicStudioUIState

    @EnvironmentObject var engine: EngineRunner
    @EnvironmentObject var aiAuth: AIAuthManager
    @Environment(\.dismiss) private var dismiss

    @State private var showAIAuth = false
    @State private var showEngineLog = false
    @State private var waveformPeaks: [CGFloat] = []
    // Observes the UI language directly so the sheet re-lays itself out (pane order, direction)
    // even if the host view is not rebuilt.
    @AppStorage(L.key) private var uiLang = "he"
    private var layoutDirection: LayoutDirection { L.direction(for: uiLang) }

    private var hasCam: Bool { session.has("camera.mov") }
    private var hasScreen: Bool { session.has("screen.mov") }
    private var hasCleanAudio: Bool { session.has("mic_clean.wav") }

    private var activeProvider: AIProviderKind {
        AIProviderKind(rawValue: edit.aiProvider) ?? aiAuth.selectedProvider
    }

    private var activeClipAtPlayhead: SocialClip? {
        edit.clips.first { preview.time >= $0.start && preview.time <= $0.end }
    }

    private var selectedClip: SocialClip? {
        edit.clips.first { $0.id == ui.selectedClipID }
    }

    private var monitorClipContext: SocialClip? {
        if let selected = selectedClip, ui.previewClipInVerticalMode {
            return selected
        }
        return activeClipAtPlayhead
    }

    var body: some View {
        VStack(spacing: 0) {
            topToolbar

            ExportBar(session: session, edit: $edit, provider: activeProvider)

            if showEngineLog || (!engine.running && !engine.lastOK && !engine.log.isEmpty) {
                engineLogDrawer
            }

            // HSplitView does not reliably mirror with the layout direction: pane order is explicit.
            // LTR = [stage | inspector], RTL = [inspector | stage]; each pane gets the UI direction back.
            HSplitView {
                if layoutDirection == .rightToLeft {
                    inspectorPane.environment(\.layoutDirection, layoutDirection)
                    stagePane.environment(\.layoutDirection, layoutDirection)
                } else {
                    stagePane.environment(\.layoutDirection, layoutDirection)
                    inspectorPane.environment(\.layoutDirection, layoutDirection)
                }
            }
            .environment(\.layoutDirection, .leftToRight)
        }
        .frame(minWidth: 1060, idealWidth: 1380, minHeight: 660, idealHeight: 860)
        .background(Theme.canvas)
        .tint(Theme.accent)
        .uiLanguage()
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showAIAuth) {
            AIAuthSheet()
                .environmentObject(aiAuth)
                .environment(\.layoutDirection, layoutDirection)
        }
        .task(id: "\(session.id)-\(hasCleanAudio)-\(preview.useStudioAudio)") {
            await loadWaveform()
        }
    }

    // Left / Center Main Stage + Transport + NLE Multi-Track Timeline
    private var stagePane: some View {
        VStack(spacing: Theme.Space.sm + 2) {
            monitorStage
            transportBar
            if segments.isEmpty {
                missingTranscriptBanner
            }
            if let summary = edit.aiSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                aiSummaryBanner(summary)
            }
            PremiereTimelineView(
                duration: preview.duration,
                time: preview.time,
                edit: edit,
                segments: segments,
                hasCleanAudio: hasCleanAudio,
                useStudioAudio: preview.useStudioAudio,
                waveformPeaks: waveformPeaks,
                zoom: $ui.timelineZoom,
                selectedClipID: $ui.selectedClipID,
                onSeek: { preview.seek($0) },
                onSelectClip: { clip in
                    ui.selectedClipID = clip.id
                    preview.seek(clip.start)
                }
            )
        }
        .padding(12)
        .frame(minWidth: 620, maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.canvas)
    }

    // Premiere Inspector Panel (trailing side of the UI direction)
    private var inspectorPane: some View {
        rightInspectorPanel
            .frame(minWidth: 380, idealWidth: 420, maxWidth: 480)
            .background(Theme.canvasDeep)
            .overlay(alignment: .leading) { SRDivider(vertical: true) }
    }

    // MARK: - Top Studio Toolbar

    private var topToolbar: some View {
        HStack(spacing: 10) {
            // Studio Badge + Title
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                        .fill(Theme.accent)
                        .frame(width: 28, height: 28)
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(tr("✨ אולפן קסם AI", "✨ AI Magic Studio"))
                        .font(Theme.Typo.heading)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Text(session.title)
                        .font(Theme.Typo.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(minWidth: 60, alignment: .leading)
            }

            // Live Status / Progress Pill
            if engine.running {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(engine.step)
                        .font(Theme.Typo.subheading)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Button {
                        engine.cancel()
                    } label: {
                        Label(tr("עצור", "Stop"), systemImage: "stop.fill")
                            .font(.caption2.weight(.bold))
                    }
                    .buttonStyle(.sr(.destructive, size: .small))
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Theme.accentSoft, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.4), lineWidth: 0.5))
            }

            Spacer(minLength: 8)

            // 4-Account AI Provider Picker + AI Accounts Sheet Button
            providerControls

            // Primary Action 1: Run AI Director
            Menu {
                Button {
                    runEngine("ai_director", useEdit: true, provider: activeProvider)
                } label: {
                    Label(tr("במאי AI: נתח את כל הסרטון (חיתוכים, פרקים, אנימציות, 3+3 קליפים)", "Run AI Director (Full Video Analysis)"), systemImage: "sparkles")
                }
                Button {
                    runEngine("director_all", useEdit: true, provider: activeProvider)
                } label: {
                    Label(tr("קסם AI מלא: סאונד אולפן + תמלול + במאי AI + ייצוא הכל", "Full AI Magic Pipeline (director_all)"), systemImage: "wand.and.stars")
                }
                if segments.isEmpty {
                    Divider()
                    Button {
                        runEngine("transcribe")
                    } label: {
                        Label(tr("תמלל קודם", "Transcribe First"), systemImage: "text.bubble")
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                    Text(tr("✨ נתח הכל (במאי AI)", "✨ Run AI Director"))
                        .font(.callout.weight(.bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
            } primaryAction: {
                runEngine("ai_director", useEdit: true, provider: activeProvider)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(engine.running)

            // Primary Action 2: Pick 3+3 Clips
            Button {
                runEngine("ai_clips", useEdit: true, provider: activeProvider)
            } label: {
                Label(tr("🎬 בחר 3+3 קליפים", "🎬 Pick 3+3 Clips"), systemImage: "film.stack")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
            }
            .buttonStyle(.sr(.secondary, size: .small))
            .disabled(engine.running)

            // Primary Action 3: Export Master + 6 Clips
            Menu {
                Button {
                    runEngine("director_all", useEdit: true, provider: activeProvider)
                } label: {
                    Label(tr("ייצא מאסטר + 6 קליפים (director_all)", "Export Master + 6 Clips (director_all)"), systemImage: "sparkles.tv")
                }
                Button {
                    runEngine("render", useEdit: true)
                } label: {
                    Label(tr("ייצא רק סרטון מאסטר (render)", "Export Master Only (render)"), systemImage: "film")
                }
                Button {
                    runEngine("render_clips", useEdit: true)
                } label: {
                    Label(tr("ייצא רק 6 קליפים 9:16 (render_clips)", "Render 6 Clips Only (9:16)"), systemImage: "rectangle.split.1x2")
                }
                .disabled(edit.clips.isEmpty)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.and.arrow.up.fill")
                    Text(tr("ייצא מאסטר + 6 קליפים", "Export Master + Clips"))
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous).strokeBorder(Theme.hairlineStrong, lineWidth: 0.5))
            } primaryAction: {
                runEngine("director_all", useEdit: true, provider: activeProvider)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(engine.running)

            if !engine.log.isEmpty {
                Button {
                    showEngineLog.toggle()
                } label: {
                    Image(systemName: "terminal")
                        .font(.callout)
                        .foregroundStyle(engine.lastOK ? Color.secondary : Theme.danger)
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .help(tr("הצג לוג מנוע", "Toggle engine log"))
                .accessibilityLabel(tr("הצג לוג מנוע", "Toggle engine log"))
            }

            Button(tr("סגור", "Done")) {
                dismiss()
            }
            .buttonStyle(.sr(.secondary, size: .small))
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, Theme.Space.lg)
        .frame(height: 52)
        .background(Theme.canvas)
        .overlay(alignment: .bottom) { SRDivider() }
    }

    private var providerControls: some View {
        let p = activeProvider
        let st = aiAuth.status(for: p)
        let dotColor: Color = st.authenticated ? Theme.success : (st.installed ? Theme.warning : Theme.textTertiary)

        return HStack(spacing: 6) {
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
                    showAIAuth = true
                } label: {
                    Label(tr("נהל חשבונות AI...", "Manage AI Accounts..."), systemImage: "person.badge.key")
                }
            } label: {
                HStack(spacing: 6) {
                    Circle().fill(dotColor).frame(width: 7, height: 7)
                    Image(systemName: p.icon).font(.caption)
                    Text(p.displayName).font(.caption.weight(.semibold)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(Theme.textSecondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .srChip(isOn: false)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Button {
                showAIAuth = true
            } label: {
                Image(systemName: "person.badge.key.fill")
            }
            .buttonStyle(.srIcon(size: 28, circle: false))
            .help(tr("חשבונות AI (\(aiAuth.connectedCount)/4 מחוברים)", "AI Accounts (\(aiAuth.connectedCount)/4 connected)"))
            .accessibilityLabel(tr("חשבונות AI", "AI Accounts"))
        }
    }

    private var engineLogDrawer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(engine.lastOK ? tr("לוג מנוע AI", "Engine Log") : tr("שגיאה במנוע AI — בדוק פרטים", "Engine Error — See Log"))
                    .font(.caption.bold())
                    .foregroundStyle(engine.lastOK ? Color.secondary : Theme.danger)
                Spacer()
                Button(tr("הסתר", "Hide")) { showEngineLog = false }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            ScrollView {
                Text(engine.log.suffix(60).joined(separator: "\n"))
                    .font(.system(size: 10, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(height: 90)
            .padding(6)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            .environment(\.layoutDirection, .leftToRight)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.35))
        .overlay(alignment: .bottom) {
            SRDivider()
        }
    }

    // MARK: - Video Monitor

    private var monitorStage: some View {
        let clipBanner = monitorClipContext
        let useVertical = ui.previewClipInVerticalMode && clipBanner != nil
        let layoutOverride = useVertical ? (clipBanner?.layout ?? "split") : nil
        let aspectOverride: CGFloat? = useVertical ? (9.0 / 16.0) : nil

        return ZStack(alignment: .top) {
            StageMonitorView(
                preview: preview,
                edit: $edit,
                segments: segments,
                hasCam: hasCam,
                hasScreen: hasScreen,
                layoutOverride: layoutOverride,
                aspectOverride: aspectOverride
            )
            .frame(maxWidth: .infinity, minHeight: 220, maxHeight: .infinity)
            .padding(6)
            .background(Color.black, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))

            if let clip = clipBanner {
                clipHighlightBanner(clip, isVerticalPreview: useVertical)
                    .padding(.top, 14)
                    .padding(.horizontal, 18)
            }
        }
    }

    private func clipHighlightBanner(_ clip: SocialClip, isVerticalPreview: Bool) -> some View {
        let isStory = clip.kind == "story"
        let accent: Color = isStory ? Theme.accent : Theme.warning

        return HStack(spacing: 10) {
            Text(isStory ? tr("STORY · 9:16", "STORY · 9:16") : tr("REEL / TIKTOK · 9:16", "REEL / TIKTOK · 9:16"))
                .font(.system(size: 10, weight: .heavy))
                .foregroundStyle(isStory ? .white : .black)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(accent, in: Capsule())

            VStack(alignment: .leading, spacing: 1) {
                Text(clip.title.isEmpty ? clip.id : clip.title)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if !clip.hook.isEmpty {
                    Text(clip.hook)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            Text("\(clip.score)/100")
                .font(.caption2.bold().monospacedDigit())
                .foregroundStyle(accent)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(accent.opacity(0.16), in: Capsule())

            Button {
                ui.selectedClipID = clip.id
                ui.previewClipInVerticalMode.toggle()
            } label: {
                Label(
                    isVerticalPreview ? tr("מסך מלא", "Master View") : tr("תצוגת 9:16", "9:16 View"),
                    systemImage: isVerticalPreview ? "rectangle.ratio.16.to.9" : "rectangle.ratio.9.to.16"
                )
                .font(.caption2.weight(.semibold))
            }
            .buttonStyle(.sr(.primary, size: .small))
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous).strokeBorder(accent.opacity(0.55), lineWidth: 1))
        .shadow(color: .black.opacity(0.30), radius: 8, y: 2)
    }

    // MARK: - Transport Bar

    private var transportBar: some View {
        HStack(spacing: 10) {
            // Transport cluster (-5s / play / +5s / timecode / A-B): always LTR, like a tape deck.
            HStack(spacing: 10) {
                Button {
                    preview.seek(preview.time - 5)
                } label: {
                    Label("-5s", systemImage: "gobackward.5")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .controlSize(.small)
                .help(tr("אחורה 5 שניות", "Back 5 seconds"))
                .accessibilityLabel(tr("אחורה 5 שניות", "Back 5 seconds"))

                Button {
                    preview.toggle()
                } label: {
                    Image(systemName: preview.playing ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.srIcon(size: 34, selected: false, tint: Theme.textPrimary))
                .help(preview.playing ? tr("השהה", "Pause") : tr("נגן", "Play"))
                .accessibilityLabel(preview.playing ? tr("השהה", "Pause") : tr("נגן", "Play"))

                Button {
                    preview.seek(preview.time + 5)
                } label: {
                    Label("+5s", systemImage: "goforward.5")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .controlSize(.small)
                .help(tr("קדימה 5 שניות", "Forward 5 seconds"))
                .accessibilityLabel(tr("קדימה 5 שניות", "Forward 5 seconds"))

                Text("\(premiereTimecode(preview.time)) / \(premiereTimecode(preview.duration))")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Theme.well, in: RoundedRectangle(cornerRadius: Theme.Radius.xs + 1, style: .continuous))

                if hasCleanAudio {
                    SRSegmented(
                        selection: Binding(
                            get: { preview.useStudioAudio },
                            set: { next in
                                Task { await reloadPreviewPreservingTime(useStudioAudio: next) }
                            }
                        ),
                        segments: [SRSegment(true, tr("אולפן A", "Studio A")), SRSegment(false, tr("מקור B", "Original B"))],
                        compact: true
                    )
                    .frame(width: 140)
                    .help(tr("השוואת A/B בין סאונד אולפן מעובד למיקרופון מקורי", "A/B compare processed Studio audio vs Original mic"))
                }
            }
            .ltrIsland()

            Spacer(minLength: 8)

            // Clip (spoken) language: language names are shown in their own language on purpose.
            Menu {
                Button("עברית") { edit.lang = "he" }
                Button("English") { edit.lang = "en" }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "globe")
                        .font(.caption)
                    Text(edit.lang == "en" ? "English" : "עברית")
                        .font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .srChip(isOn: false)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(tr("שפת הדיבור של ההקלטה (כתוביות ותמלול)", "Spoken language of the recording (captions & transcript)"))
            .accessibilityLabel(tr("שפת הדיבור", "Spoken language"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .srSurface(radius: Theme.Radius.md, style: .flat)
    }

    private var missingTranscriptBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "text.bubble.fill")
                .font(.caption)
                .foregroundStyle(Theme.warning)
            Text(tr("אין עדיין תמלול — תמלל תחילה עבור במאי AI, או הפעל \"ייצא מאסטר + 6 קליפים\" שמריץ הכל אוטומטית.",
                    "No transcript yet — transcribe first for AI Director, or click \"Export Master + Clips\" to run the full pipeline."))
                .font(.caption)
                .foregroundStyle(.white.opacity(0.88))
            Spacer()
            Button {
                runEngine("transcribe")
            } label: {
                Label(tr("תמלל עכשיו", "Transcribe Now"), systemImage: "waveform.and.mic")
                    .font(.caption2.weight(.bold))
            }
            .buttonStyle(.sr(.primary, size: .small))
            .controlSize(.small)
            .disabled(engine.running)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous).strokeBorder(Theme.warning.opacity(0.30), lineWidth: 0.5))
    }

    private func aiSummaryBanner(_ summary: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "sparkles")
                .font(.caption)
                .foregroundStyle(Theme.accent)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("סיכום במאי AI", "AI Director Summary"))
                    .font(.caption2.bold())
                    .foregroundStyle(Theme.accent)
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous).strokeBorder(Theme.accent.opacity(0.28), lineWidth: 0.5))
    }

    // MARK: - Right Premiere Inspector Panel

    private var rightInspectorPanel: some View {
        VStack(spacing: 0) {
            SRSegmented(
                selection: $ui.inspectorTab,
                segments: MagicInspectorTab.allCases.map { SRSegment($0, $0.label) },
                compact: true
            )
            .padding(Theme.Space.md)

            SRDivider()

            switch ui.inspectorTab {
            case .cuts:
                cutsInspectorTab
            case .clips:
                clipsInspectorTab
            case .chaptersAndAnimations:
                chaptersAndAnimationsTab
            }
        }
    }

    // MARK: Tab 1 — AI Cuts & Review

    private var cutsInspectorTab: some View {
        let acceptedCuts = edit.cuts.filter(\.accepted)
        let rejectedCount = edit.cuts.count - acceptedCuts.count
        let savedSeconds = acceptedCuts.reduce(0.0) { $0 + max(0, $1.end - $1.start) }

        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr("זמן שנחסך מחיתוכים מאושרים", "Time Saved by Accepted Cuts"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(L.ltr(premiereTimecode(savedSeconds)) + " (" + secondsLabel(savedSeconds.rounded(), decimals: 0) + ")")
                            .font(.title3.bold().monospacedDigit())
                            .foregroundStyle(Theme.success)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(tr("\(acceptedCuts.count) מאושרים", "\(acceptedCuts.count) accepted"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.success)
                        Text(tr("\(rejectedCount) מבוטלים", "\(rejectedCount) rejected"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        for i in edit.cuts.indices { edit.cuts[i].accepted = true }
                    } label: {
                        Label(tr("אשר הכל", "Accept All"), systemImage: "checkmark.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.sr(.secondary, size: .small))
                    .controlSize(.small)
                    .disabled(edit.cuts.isEmpty)

                    Button {
                        for i in edit.cuts.indices { edit.cuts[i].accepted = false }
                    } label: {
                        Label(tr("בטל הכל", "Reject All"), systemImage: "xmark.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.sr(.destructive, size: .small))
                    .controlSize(.small)
                    .disabled(edit.cuts.isEmpty)
                }
            }
            .padding(12)
            .background(Theme.well)

            Divider().opacity(0.2)

            if edit.cuts.isEmpty {
                ScrollView {
                    VStack(spacing: 10) {
                        Image(systemName: "scissors")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(tr("אין עדיין חיתוכים", "No Cuts Yet"))
                            .font(.headline)
                        Text(tr("אין מה לאשר כרגע. לא נמצאו גמגומים. אפשר ללחוץ \"ייצא הכל\" למעלה.",
                                "Nothing to accept right now: no stumbles found. You can press \"Export Everything\" above."))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.success)
                            .multilineTextAlignment(.center)
                        Text(tr("הפעל \"✨ נתח הכל (במאי AI)\" כדי שה-AI יזהה גמגומים, טייקים חוזרים ושתיקות עם הסבר לכל חיתוך.",
                                "Run \"✨ Run AI Director\" so AI detects stumbles, retakes, and filler with explanations for every cut."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button {
                            runEngine("ai_director", useEdit: true, provider: activeProvider)
                        } label: {
                            Label(tr("✨ נתח הכל (במאי AI)", "✨ Run AI Director"), systemImage: "sparkles")
                        }
                        .buttonStyle(.sr(.primary, size: .small))
                        .disabled(engine.running)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(edit.cuts.indices, id: \.self) { i in
                            cutReviewRow(index: i)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func cutReviewRow(index i: Int) -> some View {
        guard i < edit.cuts.count else { return AnyView(EmptyView()) }
        let cut = edit.cuts[i]
        let dur = max(0, cut.end - cut.start)
        let badgeColor: Color = {
            switch cut.source {
            case "ai-director": return Theme.accent
            case "claude", "claude-auto", "ai", "ai-auto": return Theme.warning
            case "voice": return Theme.info
            case "marker": return Theme.success
            default: return Theme.danger
            }
        }()

        return AnyView(
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Button {
                        preview.seek(cut.start)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "play.fill").font(.system(size: 8))
                            Text("\(premiereTimecode(cut.start)) – \(premiereTimecode(cut.end))")
                                .font(.caption.monospacedDigit().weight(.semibold))
                        }
                    }
                    .buttonStyle(.sr(.secondary, size: .small))
                    .controlSize(.mini)
                    .environment(\.layoutDirection, .leftToRight)

                    Text(secondsLabel(dur))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Text(cutSourceDisplayName(cut.source))
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.22), in: Capsule())
                        .foregroundStyle(badgeColor)

                    Spacer()

                    // 1-Click Accept / Reject Toggle
                    Button {
                        if i < edit.cuts.count {
                            edit.cuts[i].accepted.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: cut.accepted ? "checkmark" : "xmark")
                                .font(.system(size: 10, weight: .bold))
                            Text(cut.accepted ? tr("מאושר", "Accepted") : tr("מבוטל", "Rejected"))
                                .font(.caption2.weight(.bold))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .foregroundStyle(cut.accepted ? Color.white : Color.secondary)
                        .background(
                            cut.accepted ? Theme.success.opacity(0.85) : Theme.surfaceHover,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().stroke(cut.accepted ? Theme.success : Theme.danger.opacity(0.45), lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(cut.accepted ? tr("לחץ לביטול החיתוך (✕)", "Click to reject cut (✕)") : tr("לחץ לאישור החיתוך (✓)", "Click to accept cut (✓)"))
                }

                if let reason = cut.reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(cut.accepted ? Color.white.opacity(0.92) : Color.secondary)
                        .strikethrough(!cut.accepted)
                } else if let snippet = overlappingTranscriptText(start: cut.start, end: cut.end) {
                    Text(snippet)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(cut.accepted ? Theme.well : Theme.well)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(cut.accepted ? badgeColor.opacity(0.35) : Theme.surfaceHover, lineWidth: 1)
            )
            .opacity(cut.accepted ? 1.0 : 0.72)
        )
    }

    // MARK: Tab 2 — 3+3 Social & Story Clips Gallery

    private var clipsInspectorTab: some View {
        let socialClips = edit.clips.filter { $0.kind == "social" }
        let storyClips = edit.clips.filter { $0.kind == "story" }
        let otherClips = edit.clips.filter { $0.kind != "social" && $0.kind != "story" }

        return VStack(spacing: 0) {
            VStack(spacing: 8) {
                Button {
                    runEngine("render_clips", useEdit: true)
                } label: {
                    Label(
                        tr("ייצא את כל 6 הקליפים (עם כתוביות וסאונד אולפן)", "Render All 6 Clips (Captions + Studio Audio)"),
                        systemImage: "sparkles.tv.fill"
                    )
                    .font(.caption.weight(.bold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.sr(.primary, size: .small))
                .controlSize(.regular)
                .disabled(engine.running || edit.clips.isEmpty)

                HStack(spacing: 8) {
                    Button {
                        runEngine("ai_clips", useEdit: true, provider: activeProvider)
                    } label: {
                        Label(tr("בחר 3+3 קליפים מחדש", "Pick 3+3 Clips"), systemImage: "film.stack")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.sr(.secondary, size: .small))
                    .controlSize(.small)
                    .disabled(engine.running)

                    let renderedCount = edit.clips.filter { session.resolvedClipURL($0) != nil }.count
                    Text(tr("\(renderedCount)/\(edit.clips.count) מוכנים", "\(renderedCount)/\(edit.clips.count) ready"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                }
            }
            .padding(12)
            .background(Theme.well)

            Divider().opacity(0.2)

            if edit.clips.isEmpty {
                ScrollView {
                    VStack(spacing: 12) {
                        Image(systemName: "rectangle.stack.badge.play")
                            .font(.largeTitle)
                            .foregroundStyle(Theme.warning)
                        Text(tr("אין עדיין קליפים לרשתות ולסטורי", "No Social or Story Clips Yet"))
                            .font(.headline)
                        Text(tr("ה-AI יבחר 3 קליפים ויראליים לרשתות חברתיות (30–60 שנ׳) + 3 קליפים חדים לסטורי (10–25 שנ׳) בפורמט 9:16.",
                                "AI will pick 3 viral Social clips (30–60s) + 3 punchy Story clips (10–25s) in 9:16 vertical format."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button {
                            runEngine("ai_clips", useEdit: true, provider: activeProvider)
                        } label: {
                            Label(tr("🎬 בחר 3+3 קליפים", "🎬 Pick 3+3 Clips"), systemImage: "sparkles")
                        }
                        .buttonStyle(.sr(.primary, size: .small))
                        .disabled(engine.running)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !socialClips.isEmpty {
                            clipSectionHeader(
                                title: tr("3 קליפים לרשתות חברתיות (Reels / TikTok / Shorts · 9:16)", "3 Social Clips (Reels / TikTok / Shorts · 9:16)"),
                                count: socialClips.count,
                                color: Theme.warning
                            )
                            ForEach(socialClips) { clip in
                                if let binding = bindingForClip(clip.id) {
                                    clipGalleryCard(binding)
                                }
                            }
                        }

                        if !storyClips.isEmpty {
                            clipSectionHeader(
                                title: tr("3 קליפים קצרים לסטורי (Stories · 9:16)", "3 Short Story Clips (Stories · 9:16)"),
                                count: storyClips.count,
                                color: Theme.accent
                            )
                            ForEach(storyClips) { clip in
                                if let binding = bindingForClip(clip.id) {
                                    clipGalleryCard(binding)
                                }
                            }
                        }

                        if !otherClips.isEmpty {
                            clipSectionHeader(
                                title: tr("קליפים נוספים", "More Clips"),
                                count: otherClips.count,
                                color: Theme.info
                            )
                            ForEach(otherClips) { clip in
                                if let binding = bindingForClip(clip.id) {
                                    clipGalleryCard(binding)
                                }
                            }
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func clipSectionHeader(title: String, count: Int, color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title)
                .font(.caption.bold())
                .foregroundStyle(color)
            Spacer()
            Text("\(count)")
                .font(.caption2.bold().monospacedDigit())
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(color.opacity(0.18), in: Capsule())
                .foregroundStyle(color)
        }
    }

    private func clipGalleryCard(_ binding: Binding<SocialClip>) -> some View {
        let clip = binding.wrappedValue
        let isStory = clip.kind == "story"
        let accent: Color = isStory ? Theme.accent : Theme.warning
        let isSelected = ui.selectedClipID == clip.id
        let outputURL = session.resolvedClipURL(clip)
        let isRenderingThis = engine.running
            && engine.activeCommand == "render_clips"
            && (engine.activeArgs.isEmpty || engine.activeArgs.contains(clip.id))

        return VStack(alignment: .leading, spacing: 8) {
            // Top Meta Row: Score + Time Range + Layout Badge
            HStack(spacing: 6) {
                HStack(spacing: 3) {
                    Image(systemName: "flame.fill").font(.system(size: 10))
                    Text("\(clip.score)/100")
                        .font(.caption2.bold().monospacedDigit())
                }
                .foregroundStyle(clip.score >= 90 ? Theme.success : accent)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background((clip.score >= 90 ? Theme.success : accent).opacity(0.18), in: Capsule())

                Text("\(premiereTimecode(clip.start)) – \(premiereTimecode(clip.end)) · \(secondsLabel(clip.duration.rounded(), decimals: 0))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .environment(\.layoutDirection, .leftToRight)

                Spacer(minLength: 4)

                Menu {
                    Button(tr("9:16 מפוצל", "9:16 Split")) { binding.wrappedValue.layout = "split" }
                    Button(tr("9:16 פודקאסט", "9:16 Podcast")) { binding.wrappedValue.layout = "podcast" }
                } label: {
                    Text(clip.layout == "podcast" ? tr("9:16 פודקאסט", "9:16 Podcast") : tr("9:16 מפוצל", "9:16 Split"))
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Theme.surfaceHover, in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            // Editable Title
            TextField(tr("כותרת הקליפ...", "Clip title..."), text: binding.title)
                .srField()
                .font(.callout.weight(.semibold))

            // Editable Hook
            TextField(tr("הוק פתיחה (Hook)...", "Opening hook..."), text: binding.hook, axis: .vertical)
                .srField()
                .font(.caption)
                .lineLimit(1...3)

            // AI Reason
            if !clip.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10))
                        .foregroundStyle(accent)
                        .padding(.top, 2)
                    Text(clip.reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            // Action Buttons (two rows so Hebrew labels never clip at the inspector's minimum width)
            HStack(spacing: 6) {
                Button {
                    ui.selectedClipID = clip.id
                    preview.seek(clip.start)
                } label: {
                    Label(tr("תצוגה בציר", "Preview on Timeline"), systemImage: "scope")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .controlSize(.small)

                Button {
                    runEngine("render_clips", useEdit: true, args: ["--clip-id", clip.id])
                } label: {
                    if isRenderingThis {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text(tr("מייצא...", "Rendering..."))
                                .font(.caption2.weight(.semibold))
                        }
                    } else {
                        Label(tr("ייצא קליפ", "Render"), systemImage: "arrow.down.circle")
                            .font(.caption2.weight(.semibold))
                    }
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .controlSize(.small)
                .disabled(engine.running)

                Spacer(minLength: 0)
            }

            if let url = outputURL {
                HStack(spacing: 6) {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Label(tr("נגן MP4", "Play MP4"), systemImage: "play.fill")
                            .font(.caption2.weight(.bold))
                    }
                    .buttonStyle(.sr(.primary, size: .small))
                    .controlSize(.small)

                    Button(tr("הצג בפיינדר", "Show in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .buttonStyle(.sr(.secondary, size: .small))
                    .controlSize(.small)

                    Spacer(minLength: 0)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 11)
                .fill(isSelected ? accent.opacity(0.11) : Theme.well)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .stroke(isSelected ? accent.opacity(0.8) : accent.opacity(0.25), lineWidth: isSelected ? 1.5 : 1)
        )
    }

    // MARK: Tab 3 — Chapters & Animations

    private var chaptersAndAnimationsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Chapters Section
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(tr("פרקים (\(edit.chapters.count))", "Chapters (\(edit.chapters.count))"), systemImage: "bookmark.fill")
                            .font(.caption.bold())
                            .foregroundStyle(Theme.info)
                        Spacer()
                    }

                    HStack(spacing: 6) {
                        TextField(tr("הוסף פרק בזמן \(L.ltr(premiereTimecode(preview.time)))...", "Add chapter at \(premiereTimecode(preview.time))..."), text: $ui.newChapterTitle)
                            .srField()
                            .font(.caption)
                            .onSubmit(addChapterAtPlayhead)
                        Button(tr("הוסף", "Add"), action: addChapterAtPlayhead)
                            .buttonStyle(.sr(.secondary, size: .small))
                            .controlSize(.small)
                    }

                    if edit.chapters.isEmpty {
                        Text(tr("אין עדיין פרקים. הפעל \"במאי AI\" כדי ליצור פרקים אוטומטית או הוסף ידנית.",
                                "No chapters yet. Run AI Director to auto-generate chapters or add manually."))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 6) {
                            ForEach(edit.chapters) { chapter in
                                HStack(spacing: 8) {
                                    Button(premiereTimecode(chapter.start)) {
                                        preview.seek(chapter.start)
                                    }
                                    .buttonStyle(.sr(.secondary, size: .small))
                                    .controlSize(.mini)
                                    .font(.caption2.monospacedDigit())
                                    .environment(\.layoutDirection, .leftToRight)

                                    if let chBinding = bindingForChapter(chapter.id) {
                                        TextField("", text: chBinding.title)
                                            .textFieldStyle(.plain)
                                            .font(.caption.weight(.medium))
                                    }

                                    Spacer()

                                    Button {
                                        edit.chapters.removeAll { $0.id == chapter.id }
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption2)
                                            .foregroundStyle(Theme.danger)
                                    }
                                    .buttonStyle(.plain)
                                    .help(tr("מחק פרק", "Delete chapter"))
                                    .accessibilityLabel(tr("מחק פרק", "Delete chapter"))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(Theme.well, in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                }
                .padding(10)
                .background(Theme.well, in: RoundedRectangle(cornerRadius: 10))

                // Animations Section
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(tr("אנימציות מצגת (\(edit.animations.count))", "Animations (\(edit.animations.count))"), systemImage: "sparkles.rectangle.stack")
                            .font(.caption.bold())
                            .foregroundStyle(Theme.accent)
                        Spacer()
                        Button {
                            runEngine("ai_animate", useEdit: true, provider: activeProvider)
                        } label: {
                            Label(tr("הצע עם AI", "AI Suggest"), systemImage: "sparkles")
                                .font(.caption2)
                        }
                        .buttonStyle(.sr(.secondary, size: .small))
                        .controlSize(.mini)
                        .disabled(engine.running || segments.isEmpty)
                    }

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                        addAnimChip("lower_third", "person.text.rectangle", tr("כותרת שם", "Lower Third"))
                        addAnimChip("callout", "lightbulb.fill", tr("הדגשה", "Callout"))
                        addAnimChip("chapter", "bookmark.square.fill", tr("פרק", "Chapter"))
                        addAnimChip("zoom", "plus.magnifyingglass", tr("זום מצגת", "Slide Zoom"))
                        addAnimChip("emoji_pop", "sparkles", tr("פופ אייקון", "Pop Badge"))
                    }

                    if edit.animations.isEmpty {
                        Text(tr("אין עדיין אנימציות. הוסף כאן בזמן הנוכחי או הפעל במאי AI.",
                                "No animations yet. Add at playhead above or run AI Director."))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(edit.animations) { anim in
                                if let binding = bindingForAnimation(anim.id) {
                                    studioAnimationRow(binding)
                                }
                            }
                        }
                    }
                }
                .padding(10)
                .background(Theme.well, in: RoundedRectangle(cornerRadius: 10))
            }
            .padding(12)
        }
    }

    private func addAnimChip(_ type: String, _ icon: String, _ label: String) -> some View {
        Button {
            addAnimationAtPlayhead(type: type)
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

    private func studioAnimationRow(_ binding: Binding<OverlayAnimation>) -> some View {
        let anim = binding.wrappedValue
        let isExpanded = ui.expandedAnimationID == anim.id
        let accentColor = Color(hex: anim.accent)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(accentColor).frame(width: 8, height: 8)

                Button(premiereTimecode(anim.start)) {
                    preview.seek(anim.start)
                }
                .buttonStyle(.sr(.secondary, size: .small))
                .controlSize(.mini)
                .font(.caption2.monospacedDigit())
                .environment(\.layoutDirection, .leftToRight)

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        ui.expandedAnimationID = isExpanded ? nil : anim.id
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(anim.title.isEmpty ? OverlayAnimation.typeLabel(anim.type) : anim.title)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Text("\(OverlayAnimation.typeLabel(anim.type)) · \(secondsLabel(anim.duration))")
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
                    edit.animations.removeAll { $0.id == anim.id }
                    if ui.expandedAnimationID == anim.id { ui.expandedAnimationID = nil }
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
                            tr("תת-כותרת", "Subtitle"),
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
                        Text(secondsLabel(anim.duration))
                            .font(.caption2.monospacedDigit())
                            .fixedSize()
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(8)
        .background(Theme.well, in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Studio Helpers

    private func runEngine(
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

    private func reloadPreviewPreservingTime(useStudioAudio: Bool) async {
        let savedTime = preview.time
        let wasPlaying = preview.playing
        await preview.load(
            session,
            useBackground: edit.background != "none",
            useStudioAudio: useStudioAudio,
            includeSystemAudio: edit.includeSystemAudio
        )
        preview.seek(savedTime)
        if wasPlaying { preview.play() }
    }

    private func bindingForClip(_ id: String) -> Binding<SocialClip>? {
        guard edit.clips.contains(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { edit.clips.first(where: { $0.id == id }) ?? SocialClip(id: id) },
            set: { updated in
                if let idx = edit.clips.firstIndex(where: { $0.id == id }) {
                    edit.clips[idx] = updated
                }
            }
        )
    }

    private func bindingForChapter(_ id: String) -> Binding<ChapterMark>? {
        guard edit.chapters.contains(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { edit.chapters.first(where: { $0.id == id }) ?? ChapterMark(id: id, start: 0, title: "") },
            set: { updated in
                if let idx = edit.chapters.firstIndex(where: { $0.id == id }) {
                    edit.chapters[idx] = updated
                }
            }
        )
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

    private func addChapterAtPlayhead() {
        let trimmed = ui.newChapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? tr("פרק \(edit.chapters.count + 1)", "Chapter \(edit.chapters.count + 1)") : trimmed
        edit.chapters.append(ChapterMark(start: preview.time, title: title))
        edit.chapters.sort { $0.start < $1.start }
        ui.newChapterTitle = ""
    }

    private func addAnimationAtPlayhead(type: String) {
        let title: String
        let sub: String?
        let pos: String
        let accent: String
        let dur: Double

        switch type {
        case "lower_third":
            title = tr("הדובר", "Presenter")
            sub = tr("תפקיד / נושא", "Role or Topic")
            pos = "bl"; accent = "#0A84FF"; dur = 4.0
        case "chapter":
            title = tr("פרק חדש", "New Chapter")
            sub = tr("נקודת מפתח", "Key Section")
            pos = "tl"; accent = "#BF5AF2"; dur = 3.5
        case "zoom":
            title = tr("זום על פרט במצגת", "Slide Focus Zoom")
            sub = nil
            pos = "center"; accent = "#30D158"; dur = 3.0
        case "emoji_pop":
            title = "🔥 " + tr("טיפ חשוב!", "Pro Tip!")
            sub = nil
            pos = "tr"; accent = "#FF9F0A"; dur = 2.5
        default:
            title = tr("תובנה מרכזית", "Key Takeaway")
            sub = tr("הדגשה", "Highlight")
            pos = "br"; accent = "#FF3B30"; dur = 3.5
        }

        let item = OverlayAnimation(
            id: UUID().uuidString,
            type: type,
            start: preview.time,
            duration: dur,
            title: title,
            subtitle: sub,
            position: pos,
            accent: accent,
            zoomX: 0.5,
            zoomY: 0.5,
            zoomScale: 1.20,
            source: nil
        )
        edit.animations.append(item)
        edit.animations.sort { $0.start < $1.start }
        ui.expandedAnimationID = item.id
    }

    private func overlappingTranscriptText(start: Double, end: Double) -> String? {
        let hits = segments.filter { $0.end > start + 0.05 && $0.start < end - 0.05 }
        guard !hits.isEmpty else { return nil }
        return hits.map(\.text).joined(separator: " ")
    }

    private func loadWaveform() async {
        let useClean = hasCleanAudio && preview.useStudioAudio
        let targetName = useClean ? "mic_clean.wav" : "mic.wav"
        guard session.has(targetName) else {
            waveformPeaks = []
            return
        }
        let url = session.file(targetName)
        let peaks = await Task.detached(priority: .utility) {
            Self.sampleWaveformPeaks(url: url, buckets: 220)
        }.value
        waveformPeaks = peaks
    }

    nonisolated private static func sampleWaveformPeaks(url: URL, buckets: Int) -> [CGFloat] {
        guard buckets > 0, let file = try? AVAudioFile(forReading: url) else { return [] }
        let totalFrames = file.length
        guard totalFrames > 0 else { return [] }
        let format = file.processingFormat
        let sampleFrames: AVAudioFrameCount = 512
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: sampleFrames) else { return [] }

        var raw: [Float] = []
        raw.reserveCapacity(buckets)
        let step = max(1, totalFrames / AVAudioFramePosition(buckets))

        for i in 0..<buckets {
            let pos = min(totalFrames - 1, AVAudioFramePosition(i) * step)
            file.framePosition = pos
            buffer.frameLength = 0
            do {
                let toRead = min(sampleFrames, AVAudioFrameCount(max(1, totalFrames - pos)))
                try file.read(into: buffer, frameCount: toRead)
                if let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                    var peak: Float = 0
                    for j in 0..<Int(buffer.frameLength) {
                        let a = abs(ch[j])
                        if a > peak { peak = a }
                    }
                    raw.append(peak)
                } else {
                    raw.append(0)
                }
            } catch {
                raw.append(0)
            }
        }

        let maxPeak = max(raw.max() ?? 0.01, 0.01)
        return raw.map { val in
            let norm = CGFloat(val / maxPeak)
            return max(0.08, min(1.0, pow(norm, 0.72)))
        }
    }
}

// MARK: - Premiere-Style 5-Track NLE Timeline

struct PremiereTimelineView: View {
    let duration: Double
    let time: Double
    let edit: EditState
    let segments: [Segment]
    let hasCleanAudio: Bool
    let useStudioAudio: Bool
    let waveformPeaks: [CGFloat]
    @Binding var zoom: Double
    @Binding var selectedClipID: String?
    let onSeek: (Double) -> Void
    let onSelectClip: (SocialClip) -> Void

    /// The timeline body is an LTR island; its Hebrew/English track labels still follow the UI direction.
    @Environment(\.layoutDirection) private var uiDirection

    private let headerWidth: CGFloat = 148
    private let rulerHeight: CGFloat = 26
    private let v2Height: CGFloat = 34
    private let v1Height: CGFloat = 52
    private let t1Height: CGFloat = 34
    private let a1Height: CGFloat = 44
    private let h1Height: CGFloat = 50
    private let trackSpacing: CGFloat = 2

    private var totalTracksHeight: CGFloat {
        rulerHeight + v2Height + v1Height + t1Height + a1Height + h1Height + trackSpacing * 5
    }

    var body: some View {
        VStack(spacing: 6) {
            // Timeline Header & Zoom Controls (stat chips are dropped first when the pane is narrow)
            ViewThatFits(in: .horizontal) {
                timelineHeader(showChips: true)
                timelineHeader(showChips: false)
            }

            // Pinned Track Headers + Horizontally Zoomable/Scrollable Tracks
            GeometryReader { geo in
                let viewportWidth = max(420, geo.size.width - headerWidth)
                let contentWidth = viewportWidth * CGFloat(max(1.0, zoom))

                HStack(spacing: 0) {
                    trackHeadersColumn
                        .frame(width: headerWidth, height: totalTracksHeight)

                    ScrollView(.horizontal, showsIndicators: true) {
                        ZStack(alignment: .topLeading) {
                            // Background scrubbing surface across all track lanes
                            Color.clear
                                .frame(width: contentWidth, height: totalTracksHeight)
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onChanged { v in
                                            guard contentWidth > 0, duration > 0 else { return }
                                            let target = (Double(v.location.x) / Double(contentWidth)) * duration
                                            onSeek(max(0, min(duration, target)))
                                        }
                                )

                            VStack(spacing: trackSpacing) {
                                rulerView(width: contentWidth)
                                v2AnimationsTrack(width: contentWidth)
                                v1VideoAndCutsTrack(width: contentWidth)
                                t1CaptionsTrack(width: contentWidth)
                                a1AudioTrack(width: contentWidth)
                                h1ClipsTrack(width: contentWidth)
                            }
                            .frame(width: contentWidth)

                            // Yellow Playhead spanning ruler + ALL 5 tracks
                            playheadView(width: contentWidth)
                        }
                        .frame(width: contentWidth, height: totalTracksHeight)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline, lineWidth: 0.5))
            }
            .frame(height: totalTracksHeight + 14)
            .environment(\.layoutDirection, .leftToRight)
        }
        .padding(10)
        .srSurface(radius: Theme.Radius.md, style: .flat)
    }

    private func timelineHeader(showChips: Bool) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "timeline.selection")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                Text(tr("ציר זמן NLE (5 ערוצים)", "Premiere NLE Timeline (5 Tracks)"))
                    .font(.caption.bold())
                    .lineLimit(1)
            }

            if showChips {
                HStack(spacing: 8) {
                    statChip("\(edit.cuts.filter(\.accepted).count) \(tr("חיתוכים", "cuts"))", color: Theme.danger)
                    statChip("\(edit.chapters.count) \(tr("פרקים", "chapters"))", color: Theme.info)
                    statChip("\(edit.animations.count) \(tr("אנימציות", "anim"))", color: Theme.accent)
                    statChip("\(edit.clips.count) \(tr("קליפים", "clips"))", color: Theme.warning)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Button {
                    zoom = max(1.0, zoom - 0.5)
                } label: {
                    Image(systemName: "minus.magnifyingglass").font(.caption)
                }
                .buttonStyle(.borderless)
                .help(tr("הקטן ציר זמן", "Zoom out timeline"))
                .accessibilityLabel(tr("הקטן ציר זמן", "Zoom out timeline"))

                Slider(value: $zoom, in: 1.0...6.0, step: 0.25)
                    .frame(width: 120)
                    .accessibilityLabel(tr("זום ציר זמן", "Timeline zoom"))

                Button {
                    zoom = min(6.0, zoom + 0.5)
                } label: {
                    Image(systemName: "plus.magnifyingglass").font(.caption)
                }
                .buttonStyle(.borderless)
                .help(tr("הגדל ציר זמן", "Zoom in timeline"))
                .accessibilityLabel(tr("הגדל ציר זמן", "Zoom in timeline"))

                Text("\(String(format: "%.1fx", zoom))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 34)
            }
        }
    }

    private func statChip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }

    // MARK: Track Header Column

    private var trackHeadersColumn: some View {
        VStack(spacing: trackSpacing) {
            HStack {
                Text(premiereTimecode(time))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Text(premiereTimecode(duration))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(height: rulerHeight)
            .background(Theme.surface)

            trackLabelRow(tr("V2 · אנימציות", "V2 · Animations"), color: Theme.accent, height: v2Height)
            trackLabelRow(tr("V1 · וידאו ו-AI", "V1 · Video & AI"), color: Theme.info, height: v1Height)
            trackLabelRow(tr("T1 · כתוביות", "T1 · Captions"), color: Theme.textSecondary, height: t1Height)
            trackLabelRow(
                tr("A1 · סאונד אולפן", "A1 · Studio Audio"),
                color: hasCleanAudio ? Theme.success : Theme.textTertiary,
                height: a1Height
            )
            trackLabelRow(tr("H1 · 3+3 קליפים", "H1 · 3+3 Clips"), color: Theme.warning, height: h1Height)
        }
        .background(Theme.canvasDeep)
        .overlay(alignment: .trailing) {
            Rectangle().fill(.white.opacity(0.10)).frame(width: 1)
        }
    }

    private func trackLabelRow(_ title: String, color: Color, height: CGFloat) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: 4, height: height - 10)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 8)
        .frame(height: height)
        .background(Theme.well)
        .environment(\.layoutDirection, uiDirection)
    }

    // MARK: Ruler & Ticks

    private func rulerView(width: CGFloat) -> some View {
        let interval = tickInterval(width: width)
        let tickTimes: [Double] = {
            guard duration > 0, interval > 0 else { return [0] }
            var out: [Double] = []
            var t = 0.0
            while t <= duration + 0.001 {
                out.append(t)
                t += interval
            }
            return out
        }()

        return ZStack(alignment: .topLeading) {
            Theme.surface

            Canvas { ctx, size in
                let minorStep = interval / 4.0
                if duration > 0, minorStep > 0 {
                    var t = 0.0
                    while t <= duration {
                        let px = xPos(t, width: size.width)
                        let isMajor = abs(t.remainder(dividingBy: interval)) < 0.01
                        let h: CGFloat = isMajor ? 10 : 5
                        var p = Path()
                        p.move(to: CGPoint(x: px, y: size.height - h))
                        p.addLine(to: CGPoint(x: px, y: size.height))
                        ctx.stroke(p, with: .color(.white.opacity(isMajor ? 0.45 : 0.2)), lineWidth: 1)
                        t += minorStep
                    }
                }
            }

            ForEach(tickTimes, id: \.self) { t in
                let px = xPos(t, width: width)
                if px < width - 28 {
                    Text(premiereTimecode(t))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .offset(x: px + 3, y: 3)
                }
            }
        }
        .frame(width: width, height: rulerHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    guard width > 0, duration > 0 else { return }
                    let target = (Double(v.location.x) / Double(width)) * duration
                    onSeek(max(0, min(duration, target)))
                }
        )
    }

    // MARK: Track V2 — Animations

    private func v2AnimationsTrack(width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Theme.well

            ForEach(edit.animations) { anim in
                let x = xPos(anim.start, width: width)
                let w = max(14, xPos(anim.end, width: width) - x)
                let color: Color = anim.type == "zoom" ? Theme.info : Theme.accent

                Button {
                    onSeek(anim.start)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: anim.type == "zoom" ? "plus.magnifyingglass" : "sparkles")
                            .font(.system(size: 9, weight: .bold))
                        if w > 42 {
                            Text(anim.title.isEmpty ? OverlayAnimation.typeLabel(anim.type) : anim.title)
                                .font(.system(size: 10, weight: .semibold))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .frame(width: w, height: v2Height - 8, alignment: .leading)
                    .background(color.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(color.opacity(0.95), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .offset(x: x)
                .help("\(OverlayAnimation.typeLabel(anim.type)): \(anim.title)")
            }
        }
        .frame(width: width, height: v2Height)
    }

    // MARK: Track V1 — Video, Hatched Cuts & Pinned Chapters

    private func v1VideoAndCutsTrack(width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            // Kept Teal/Blue Video Base Bar
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Theme.accent.opacity(0.38))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Theme.accent.opacity(0.7), lineWidth: 0.5))
                .padding(.top, 18)
                .frame(width: width, height: v1Height)

            // Trim Start / End Dimmed Regions
            if edit.trimStart > 0 {
                Rectangle()
                    .fill(Color.black.opacity(0.68))
                    .frame(width: xPos(edit.trimStart, width: width), height: v1Height - 18)
                    .offset(y: 18)
            }
            if let trimEnd = edit.trimEnd, trimEnd < duration {
                let tx = xPos(trimEnd, width: width)
                Rectangle()
                    .fill(Color.black.opacity(0.68))
                    .frame(width: max(0, width - tx), height: v1Height - 18)
                    .offset(x: tx, y: 18)
            }

            // Accepted Cuts (Red/Orange Hatched) & Rejected Cuts (Muted Gray Dashed Outline)
            ForEach(Array(edit.cuts.enumerated()), id: \.offset) { _, cut in
                let cx = xPos(cut.start, width: width)
                let cw = max(4, xPos(cut.end, width: width) - cx)
                let isAI = (cut.source ?? "").hasPrefix("claude") || (cut.source ?? "").hasPrefix("ai")

                Group {
                    if cut.accepted {
                        HatchedCutView(color: isAI ? Theme.warning : Theme.danger)
                    } else {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.gray.opacity(0.10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 3)
                                    .stroke(Color.gray.opacity(0.58), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                            )
                    }
                }
                .frame(width: cw, height: v1Height - 20)
                .offset(x: cx, y: 19)
                .onTapGesture { onSeek(cut.start) }
                .help(cut.reason ?? cutSourceDisplayName(cut.source))
            }

            // Chapters Pinned Along Top of V1
            ForEach(edit.chapters) { chapter in
                let cx = xPos(chapter.start, width: width)
                Button {
                    onSeek(chapter.start)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 8))
                        Text(chapter.title)
                            .font(.system(size: 9, weight: .bold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Theme.info.opacity(0.92), in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 140, alignment: .leading)
                .offset(x: min(max(0, cx), max(0, width - 80)), y: 1)
                .help("\(premiereTimecode(chapter.start)) · \(chapter.title)")
            }
        }
        .frame(width: width, height: v1Height)
    }

    // MARK: Track T1 — Captions

    private func t1CaptionsTrack(width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Theme.well

            ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                let sx = xPos(seg.start, width: width)
                let sw = max(3, xPos(seg.end, width: width) - sx)
                let isCutAccepted = edit.cuts.contains { $0.accepted && $0.start <= seg.start + 0.05 && $0.end >= seg.end - 0.05 }

                Button {
                    onSeek(seg.start)
                } label: {
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Theme.textSecondary.opacity(isCutAccepted ? 0.10 : 0.30))
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(Theme.textSecondary.opacity(isCutAccepted ? 0.20 : 0.55), lineWidth: 0.8)
                            )
                        if sw > 40 {
                            Text(seg.text)
                                .font(.system(size: 9))
                                .foregroundStyle(.white.opacity(isCutAccepted ? 0.35 : 0.9))
                                .lineLimit(1)
                                .padding(.horizontal, 4)
                        }
                    }
                    .frame(width: sw, height: t1Height - 8)
                }
                .buttonStyle(.plain)
                .offset(x: sx)
                .help(seg.text)
            }
        }
        .frame(width: width, height: t1Height)
    }

    // MARK: Track A1 — Studio Audio Waveform

    private func a1AudioTrack(width: CGFloat) -> some View {
        let studioActive = hasCleanAudio && useStudioAudio
        let emerald = studioActive ? Theme.success : Theme.info.opacity(0.65)

        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4)
                .fill(emerald.opacity(0.12))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(emerald.opacity(0.35), lineWidth: 1))

            Canvas { ctx, size in
                let bars = waveformPeaks.isEmpty ? Array(repeating: CGFloat(0.25), count: 160) : waveformPeaks
                let count = bars.count
                guard count > 0 else { return }
                let step = size.width / CGFloat(count)
                let barW = max(1.2, step * 0.68)
                let midY = size.height / 2.0

                for i in 0..<count {
                    let amp = bars[i]
                    let h = max(3, amp * (size.height - 8))
                    let rect = CGRect(
                        x: CGFloat(i) * step,
                        y: midY - h / 2.0,
                        width: barW,
                        height: h
                    )
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(emerald.opacity(0.88)))
                }
            }

            HStack(spacing: 4) {
                Image(systemName: studioActive ? "waveform.badge.magnifyingglass" : "waveform")
                    .font(.system(size: 9, weight: .bold))
                Text(studioActive ? tr("סאונד אולפן נקי", "Studio Clean Active") : (hasCleanAudio ? tr("מיקרופון מקורי (A/B)", "Original Mic (A/B)") : tr("מיקרופון מקורי", "Raw Mic")))
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.black.opacity(0.55), in: Capsule())
            .padding(.leading, 6)
        }
        .frame(width: width, height: a1Height)
    }

    // MARK: Track H1 — 3+3 Social & Story Clips

    private func h1ClipsTrack(width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Theme.well

            ForEach(edit.clips) { clip in
                let cx = xPos(clip.start, width: width)
                let cw = max(24, xPos(clip.end, width: width) - cx)
                let isStory = clip.kind == "story"
                let color: Color = isStory ? Theme.accent : Theme.warning
                let isSelected = selectedClipID == clip.id
                let laneY: CGFloat = isStory ? 26 : 3

                Button {
                    onSelectClip(clip)
                } label: {
                    HStack(spacing: 4) {
                        Text(isStory ? "S" : "R")
                            .font(.system(size: 9, weight: .black))
                            .foregroundStyle(isStory ? .white : .black)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(color, in: RoundedRectangle(cornerRadius: 3))

                        if cw > 46 {
                            Text(clip.title.isEmpty ? clip.id : clip.title)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 5)
                    .frame(width: cw, height: 21, alignment: .leading)
                    .background(color.opacity(isSelected ? 0.42 : 0.24), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(isSelected ? Color.white : color.opacity(0.9), lineWidth: isSelected ? 1.5 : 1)
                    )
                }
                .buttonStyle(.plain)
                .offset(x: cx, y: laneY)
                .help("\(clip.title) (\(clip.score)/100)")
            }
        }
        .frame(width: width, height: h1Height)
    }

    // MARK: Yellow Playhead

    private func playheadView(width: CGFloat) -> some View {
        let px = xPos(time, width: width)

        return ZStack(alignment: .top) {
            Rectangle()
                .fill(Color.white)
                .frame(width: 1.5, height: totalTracksHeight)
                .shadow(color: .black.opacity(0.5), radius: 2)

            // Premiere-style top playhead cap
            Path { p in
                p.move(to: CGPoint(x: 0, y: 0))
                p.addLine(to: CGPoint(x: 12, y: 0))
                p.addLine(to: CGPoint(x: 12, y: 9))
                p.addLine(to: CGPoint(x: 6, y: 15))
                p.addLine(to: CGPoint(x: 0, y: 9))
                p.closeSubpath()
            }
            .fill(Color.white)
            .frame(width: 12, height: 15)
        }
        .offset(x: px - 6)
        .allowsHitTesting(false)
    }

    // MARK: Math Helpers

    private func xPos(_ t: Double, width: CGFloat) -> CGFloat {
        guard duration > 0 else { return 0 }
        let ratio = max(0, min(1, t / duration))
        return CGFloat(ratio) * width
    }

    private func tickInterval(width: CGFloat) -> Double {
        guard duration > 0, width > 0 else { return 10 }
        let pixelsPerSec = Double(width) / duration
        let candidates: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
        for c in candidates {
            if c * pixelsPerSec >= 68 {
                return c
            }
        }
        return 600
    }
}

private struct HatchedCutView: View {
    let color: Color

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(color.opacity(0.28)))
            var path = Path()
            let step: CGFloat = 7
            var x: CGFloat = -size.height
            while x < size.width + size.height {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += step
            }
            context.stroke(path, with: .color(color.opacity(0.82)), lineWidth: 1.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .overlay(RoundedRectangle(cornerRadius: 3).stroke(color.opacity(0.95), lineWidth: 1))
    }
}
