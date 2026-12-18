import SwiftUI
import AVFoundation
import AppKit
import UniformTypeIdentifiers

struct RecordView: View {
    @EnvironmentObject var recorder: Recorder
    @EnvironmentObject var aiAuth: AIAuthManager

    @State private var customPresets: [TemplatePreset] = []
    // Persisted so the language switch (which rebuilds this view) does not collapse the teleprompter.
    @AppStorage("recordPrompterExpanded") private var isPrompterExpanded = false
    @State private var showAIAuth = false
    @State private var micStartToken = 0

    private var allPresets: [TemplatePreset] {
        TemplatePreset.builtIn + customPresets
    }

    private var effectiveLayout: String {
        if !recorder.recordScreen { return "podcast" }
        return recorder.activeLayout
    }

    private var stageAspect: CGFloat {
        effectiveLayout == "split" ? 9.0 / 16.0 : 16.0 / 9.0
    }

    var body: some View {
        ZStack {
            SRBackdrop()

            VStack(spacing: 0) {
                topBar

                ScrollView {
                    HStack(alignment: .top, spacing: Theme.Space.lg) {
                        // עמודה ראשית: תצוגה חיה של המצלמה והתבנית + בורר תבניות + שליטה ברקע חי
                        VStack(alignment: .leading, spacing: Theme.Space.md) {
                            stagePreviewCard
                            templatePickerStrip
                            liveBackgroundCard
                        }
                        .frame(minWidth: 400, maxWidth: .infinity)

                        // עמודה משנית: מקורות, מד מיקרופון חי, טלפרומפטר ו-AI
                        VStack(spacing: Theme.Space.md) {
                            sourcesCard
                            liveMicCheckCard
                            teleprompterCard
                            aiQuickStatusPill
                        }
                        .frame(width: 320)
                    }
                    .padding(.horizontal, Theme.Space.xl)
                    .padding(.top, Theme.Space.lg)
                    .padding(.bottom, Theme.Space.xxl + Theme.Space.lg)
                }

                // סרגל שליטה תחתון בסגנון composer
                recordControlsCard
                    .padding(.horizontal, Theme.Space.xl)
                    .padding(.top, Theme.Space.xs)
                    .padding(.bottom, Theme.Space.lg)
            }

            if let c = recorder.countdown {
                ZStack {
                    Color.black.opacity(0.6).ignoresSafeArea()
                    Text("\(c)")
                        .font(.system(size: 160, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .transition(.scale.combined(with: .opacity))
                        .id(c)
                }
            }
        }
        .animation(Theme.Motion.spring, value: recorder.countdown)
        .animation(Theme.Motion.spring, value: recorder.isRecording)
        .tint(Theme.accent)
        .task {
            customPresets = TemplatePreset.loadCustom()
            // A language switch rebuilds this view mid-recording: never touch devices/preview then.
            if !recorder.isRecording {
                await recorder.refreshDevices()
                recorder.startPreviewIfNeeded()
            }
            micStartToken += 1
        }
        .background(MicStartBridge(micID: recorder.micID, token: micStartToken))
        .onChange(of: recorder.cameraID) { _, _ in
            if recorder.recordCamera {
                recorder.startPreviewIfNeeded()
            }
        }
        .onChange(of: recorder.recordCamera) { _, enabled in
            if enabled {
                recorder.startPreviewIfNeeded()
            } else {
                recorder.stopPreviewIfIdle()
            }
        }
        .onDisappear {
            recorder.stopPreviewIfIdle()
            // The mic meter only exists on this screen; the editor must not keep the microphone open.
            if !recorder.isRecording && !recorder.transitioning { recorder.mic?.stop() }
        }
        .sheet(isPresented: $showAIAuth) {
            AIAuthSheet()
                .environmentObject(aiAuth)
        }
    }

    // MARK: - Header

    private var topBar: some View {
        SRTopBar(reservesWindowControls: true) {
            Text("StudioRec")
                .font(Theme.Typo.heading)
                .foregroundStyle(Theme.textPrimary)
            SRBadge(recorder.recordScreen
                    ? tr("מצגת ומצלמה", "Slides & Camera")
                    : tr("פודקאסט אולפני", "Podcast Studio"),
                    tone: .accent)
            if recorder.isRecording {
                SRRecIndicator(isPaused: recorder.isPaused, timeText: timeString(recorder.elapsed))
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        } trailing: {
            Text(tr("בדוק את התבנית, המצלמה, הרקע והמיקרופון בזמן אמת לפני הלחיצה על הקלטה.",
                    "Preview your template, live camera, background & mic in real time before hitting record."))
                .font(Theme.Typo.caption)
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
        }
    }

    // MARK: - Slots

    /// Background image gallery, directly under the mode chips whenever the camera is on.
    @ViewBuilder private var backgroundImageSlot: some View {
        if recorder.recordCamera {
            BackgroundGalleryView(recorder: recorder)
        }
    }

    /// Display thumbnails (replaces the plain dropdown) when recording a whole display.
    @ViewBuilder private var monitorPickerSlot: some View {
        if recorder.selectedWindowID.isEmpty {
            DisplayPickerView(recorder: recorder)
        } else if let notice = recorder.displayNotice {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                Text(notice).font(Theme.Typo.caption).foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 0)
                Button { recorder.displayNotice = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.srIcon(size: 22))
                    .accessibilityLabel(tr("סגור", "Dismiss"))
            }
        }
    }

    // MARK: - Live Self + Template Stage Preview

    private var stagePreviewCard: some View {
        VStack(spacing: 10) {
            GeometryReader { geo in
                let fitted = fitSize(aspect: stageAspect, in: geo.size)
                liveStageContent(size: fitted)
                    .frame(width: fitted.width, height: fitted.height)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                            .strokeBorder(Theme.hairlineStrong, lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.30), radius: 12, y: 4)
                    .frame(width: geo.size.width, height: geo.size.height)
            }
            .environment(\.layoutDirection, .leftToRight)
            .aspectRatio(stageAspect, contentMode: .fit)
            .frame(minHeight: 200, maxHeight: 420)
        }
        .srCard(padding: Theme.Space.md, radius: Theme.Radius.xl)
    }

    @ViewBuilder
    private func liveStageContent(size: CGSize) -> some View {
        let preset = recorder.selectedPreset
        let theme = StageTheme(rawValue: preset.stageTheme) ?? .midnight
        let pad = preset.screenPadding * min(size.width, size.height)
        let radius = preset.screenRadius * (size.height / 1080.0)

        ZStack(alignment: .topLeading) {
            LinearGradient(colors: theme.colors, startPoint: .topLeading, endPoint: .bottomTrailing)

            switch effectiveLayout {
            case "podcast":
                liveCameraContainer(cornerRadius: radius)
                    .padding(pad)

            case "split":
                VStack(spacing: 4) {
                    screenMockupView(size: CGSize(width: size.width, height: size.height / 2), cornerRadius: max(8, radius * 0.7))
                    liveCameraContainer(cornerRadius: max(8, radius * 0.7))
                }
                .padding(pad)

            case "side":
                HStack(spacing: 4) {
                    screenMockupView(size: CGSize(width: size.width / 2, height: size.height), cornerRadius: radius)
                    liveCameraContainer(cornerRadius: radius)
                }
                .padding(pad)

            case "present":
                HStack(spacing: max(8, pad * 0.8)) {
                    screenMockupView(size: CGSize(width: size.width * 0.68, height: size.height), cornerRadius: max(10, radius))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if recorder.recordCamera {
                        liveCameraContainer(cornerRadius: max(10, radius))
                            .frame(width: size.width * 0.29)
                    }
                }
                .padding(max(10, pad))

            case "screen":
                screenMockupView(size: size, cornerRadius: radius)
                    .padding(pad)

            default:
                // "loom" or "studio"
                screenMockupView(size: size, cornerRadius: radius)
                    .padding(pad)

                if recorder.recordCamera {
                    let bubbleSize = max(56, preset.camSize * size.height)
                    let isRounded = preset.camShape == "rounded"
                    let shapeCorner = isRounded ? bubbleSize * 0.18 : bubbleSize / 2
                    liveCameraContainer(cornerRadius: shapeCorner)
                        .frame(width: bubbleSize, height: bubbleSize)
                        .overlay(
                            RoundedRectangle(cornerRadius: shapeCorner)
                                .stroke(.white.opacity(0.92), lineWidth: 2.5)
                        )
                        .shadow(color: .black.opacity(0.55), radius: 10)
                        .position(x: preset.camX * size.width, y: preset.camY * size.height)
                }
            }

            // תגיות חיות בפינות התצוגה המקדימה
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(recorder.isRecording ? Theme.record : Theme.success)
                        .frame(width: 7, height: 7)
                    Text(recorder.isRecording ? "REC" : "LIVE")
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                    Text("· \(preset.displayName)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(.black.opacity(0.6), in: Capsule())
                .foregroundStyle(.white)

                Spacer()

                if recorder.recordCamera && recorder.liveBackground.mode != .none {
                    Label(recorder.liveBackground.mode.label, systemImage: recorder.liveBackground.mode.icon)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                }
            }
            .padding(10)
            .allowsHitTesting(false)
        }
    }

    private func screenMockupView(size: CGSize, cornerRadius: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.10, green: 0.11, blue: 0.16), Color(red: 0.06, green: 0.07, blue: 0.11)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Circle().fill(Color.red.opacity(0.75)).frame(width: 8, height: 8)
                    Circle().fill(Color.yellow.opacity(0.75)).frame(width: 8, height: 8)
                    Circle().fill(Color.green.opacity(0.75)).frame(width: 8, height: 8)
                    Spacer()
                    Text(selectedScreenTargetLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)

                Spacer()

                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.white.opacity(0.14))
                        .frame(width: min(190, size.width * 0.42), height: 12)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.white.opacity(0.08))
                        .frame(width: min(260, size.width * 0.56), height: 9)
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(.white.opacity(0.06))
                            .frame(height: max(36, size.height * 0.18))
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.accentColor.opacity(0.16))
                            .frame(height: max(36, size.height * 0.18))
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 16)

                Spacer()
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(.white.opacity(0.12), lineWidth: 1)
        )
    }

    private var selectedScreenTargetLabel: String {
        if !recorder.selectedWindowID.isEmpty,
           let win = recorder.windows.first(where: { $0.id == recorder.selectedWindowID }) {
            return win.name
        }
        return recorder.displays.first(where: { $0.id == recorder.displayID })?.name
            ?? tr("המסך שלך", "Your Screen")
    }

    @ViewBuilder
    private func liveCameraContainer(cornerRadius: CGFloat) -> some View {
        Group {
            if recorder.recordCamera {
                LiveCameraPreviewView(pipeline: recorder.cameraPipeline)
            } else {
                ZStack {
                    Color(red: 0.08, green: 0.08, blue: 0.12)
                    VStack(spacing: 8) {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(.white.opacity(0.7))
                        Text(tr("מצב אודיו בלבד", "Audio Only"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }

    // MARK: - Template Picker Strip

    private var templatePickerStrip: some View {
        SRCard(tr("תבנית צילום", "Recording Template"), icon: "rectangle.3.group", trailing: {
            Text(recorder.selectedPreset.displayName)
                .font(Theme.Typo.caption)
                .foregroundStyle(Theme.textSecondary)
        }) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm + 2) {
                    ForEach(allPresets) { preset in
                        let selected = recorder.selectedPreset.id == preset.id
                        let theme = StageTheme(rawValue: preset.stageTheme) ?? .midnight
                        Button {
                            withAnimation(Theme.Motion.spring) { recorder.applyPreset(preset) }
                        } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                                        .fill(LinearGradient(colors: theme.colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                                        .frame(width: 82, height: 48)
                                    Image(systemName: preset.icon)
                                        .font(.system(size: 17, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.92))
                                }
                                .overlay(
                                    RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                                        .strokeBorder(selected ? Theme.accent : Theme.hairline, lineWidth: selected ? 1.5 : 0.5)
                                )

                                Text(preset.displayName)
                                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                                    .lineLimit(1)
                            }
                            .padding(6)
                            .background(
                                selected ? Theme.surfacePressed : Color.clear,
                                in: RoundedRectangle(cornerRadius: Theme.Radius.md - 2, style: .continuous)
                            )
                        }
                        .buttonStyle(.srTile)
                    }
                }
                .padding(.horizontal, Theme.Space.md)
            }
            .mask(
                HStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: 14)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 14)
                }
                .environment(\.layoutDirection, .leftToRight)
            )
        }
        .disabled(recorder.isRecording)
    }

    // MARK: - Live Background Control Card

    private var liveBackgroundCard: some View {
        SRCard(tr("רקע חי במצלמה (Apple Vision)", "Live Camera Background (Apple Vision)"), icon: "person.and.background.dotted", trailing: {
            if !recorder.recordCamera {
                SRBadge(tr("המצלמה כבויה", "Camera off"), tone: .neutral)
            }
        }) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: Theme.Space.sm)], spacing: Theme.Space.sm) {
                ForEach(BackgroundMode.allCases) { mode in
                    let active = recorder.liveBackground.mode == mode
                    Button {
                        var cfg = recorder.liveBackground
                        cfg.mode = mode
                        recorder.updateLiveBackground(cfg)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: mode.icon)
                                .font(.system(size: 11, weight: .medium))
                            Text(mode.label)
                                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .padding(.horizontal, 8)
                        .srChip(isOn: active)
                    }
                    .buttonStyle(.plain)
                }
            }

            backgroundImageSlot

            if recorder.liveBackground.mode != .none {
                HStack(spacing: Theme.Space.md) {
                if recorder.liveBackground.mode == .blur {
                    Text(tr("עוצמת טשטוש", "Blur strength"))
                        .font(Theme.Typo.caption)
                        .foregroundStyle(Theme.textSecondary)
                    Slider(
                        value: Binding(
                            get: { recorder.liveBackground.blurStrength },
                            set: { val in
                                var cfg = recorder.liveBackground
                                cfg.blurStrength = val
                                recorder.updateLiveBackground(cfg)
                            }
                        ),
                        in: 0.15...1.0
                    )
                    Text("\(Int(recorder.liveBackground.blurStrength * 100))%")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 40, alignment: .trailing)
                }
                    Text(tr("קצה", "Edge"))
                        .font(Theme.Typo.caption)
                        .foregroundStyle(Theme.textSecondary)
                    Picker("", selection: Binding(
                        get: { recorder.liveBackground.edge },
                        set: { v in
                            var cfg = recorder.liveBackground
                            cfg.edge = v
                            recorder.updateLiveBackground(cfg)
                        }
                    )) {
                        ForEach(BackgroundEdge.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 220)
                    .accessibilityLabel(tr("קצה הרקע", "Background edge"))
                }
            }

            if recorder.liveBackground.mode == .gradient {
                HStack(spacing: Theme.Space.sm) {
                    Text(tr("פלטת רקע", "Gradient"))
                        .font(Theme.Typo.caption)
                        .foregroundStyle(Theme.textSecondary)
                    ForEach(GradientSwatches.all, id: \.id) { swatch in
                        let selected = recorder.liveBackground.gradientPreset == swatch.id
                        Button {
                            var cfg = recorder.liveBackground
                            cfg.gradientPreset = swatch.id
                            recorder.updateLiveBackground(cfg)
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(LinearGradient(colors: swatch.colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 14, height: 14)
                                    .overlay(Circle().strokeBorder(Theme.hairlineStrong, lineWidth: 0.5))
                                Text(swatch.label)
                                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .srChip(isOn: selected, radius: 20)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                }
            }

            if recorder.liveBackground.mode == .image {
                HStack {
                    Button {
                        if let path = pickBackgroundImage() {
                            var cfg = recorder.liveBackground
                            cfg.imagePath = path
                            recorder.updateLiveBackground(cfg)
                        }
                    } label: {
                        Label(
                            recorder.liveBackground.imagePath == nil
                                ? tr("בחר תמונת רקע...", "Choose background image...")
                                : URL(fileURLWithPath: recorder.liveBackground.imagePath!).lastPathComponent,
                            systemImage: "photo.on.rectangle"
                        )
                    }
                    .buttonStyle(.sr(.secondary, size: .small))

                    if recorder.liveBackground.imagePath != nil {
                        Button {
                            var cfg = recorder.liveBackground
                            cfg.imagePath = nil
                            recorder.updateLiveBackground(cfg)
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.srIcon(size: 24))
                        .help(tr("הסר תמונת רקע", "Remove background image"))
                        .accessibilityLabel(tr("הסר תמונת רקע", "Remove background image"))
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .disabled(!recorder.recordCamera)
        .srAnimated(recorder.liveBackground.mode)
    }

    // MARK: - Right Column: Sources, Live Mic, Controls

    private var sourcesCard: some View {
        SRCard(tr("מקורות הקלטה", "Recording Sources"), icon: "slider.horizontal.3", trailing: {
            Button {
                Task { await recorder.refreshDevices() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.srIcon(size: 24))
            .help(tr("רענן מכשירים וחלונות", "Refresh devices & windows"))
            .accessibilityLabel(tr("רענן מכשירים וחלונות", "Refresh devices & windows"))
        }) {
            Toggle(isOn: $recorder.recordScreen) {
                Label(tr("הקלט מסך / מצגת", "Record screen / slides"), systemImage: "display")
                    .font(Theme.Typo.body)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if recorder.recordScreen {
                monitorPickerSlot

                Picker(selection: $recorder.selectedWindowID) {
                    Text(tr("כל המסך", "Full Display")).tag("")
                    ForEach(recorder.windows) { w in
                        Text(w.name).tag(w.id)
                    }
                } label: {
                    Label(tr("חלון", "Window"), systemImage: "macwindow")
                        .font(Theme.Typo.body)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(width: 92, alignment: .leading)
                }
            } else {
                Text(tr("מצב פודקאסט: מצלמה ומיקרופון בלבד.", "Podcast mode: Camera & microphone only."))
                    .font(Theme.Typo.caption)
                    .foregroundStyle(Theme.textSecondary)
            }

            SRDivider()

            HStack {
                devicePicker(tr("מצלמה", "Camera"), "video", $recorder.cameraID, recorder.cameras)
                    .disabled(!recorder.recordCamera)
                Toggle("", isOn: $recorder.recordCamera)
                    .labelsHidden()
                    .accessibilityLabel(tr("הקלט מצלמה", "Record camera"))
                    .help(tr("הקלט מצלמה", "Record camera"))
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            devicePicker(tr("מיקרופון", "Mic"), "mic", $recorder.micID, recorder.mics)

            Toggle(isOn: $recorder.recordSystemAudio) {
                Label(tr("גם סאונד מהמחשב", "System audio"), systemImage: "speaker.wave.2")
                    .font(Theme.Typo.body)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .disabled(recorder.isRecording)
    }

    private var liveMicCheckCard: some View {
        MicCheckCard(isRecording: recorder.isRecording, isCapturing: recorder.isCapturingMicAudio)
    }

    /// Composer-style bottom bar: record button, time/status, active sources, pause/stop.
    private var recordControlsCard: some View {
        HStack(spacing: Theme.Space.md) {
            SRRecordButton(isRecording: recorder.isRecording, size: 44) {
                Task {
                    if recorder.isRecording { await recorder.stop() } else { await recorder.start() }
                }
            }
            .frame(width: 62, height: 62)
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .help(tr("התחל או עצור הקלטה  \(L.ltr("⇧⌘R"))", "Start or stop recording  ⇧⌘R"))

            VStack(alignment: .leading, spacing: 3) {
                Text(recorder.isRecording ? timeString(recorder.elapsed) : recorder.status)
                    .font(recorder.isRecording ? Theme.Typo.timer(22) : Theme.Typo.bodyMedium)
                    .foregroundStyle(recorder.isRecording ? Theme.record : Theme.textPrimary)
                    .lineLimit(2)
                if !recorder.isRecording {
                    SRKeycap("⇧⌘R")
                }
            }
            .frame(minWidth: 120, alignment: .leading)

            Spacer(minLength: Theme.Space.md)

            HStack(spacing: 6) {
                if recorder.recordScreen { SRBadge(tr("מסך", "Screen"), icon: "display") }
                if recorder.recordCamera { SRBadge(tr("מצלמה", "Camera"), icon: "video") }
                SRBadge(tr("מיקרופון", "Mic"), icon: "mic")
                if recorder.recordSystemAudio { SRBadge(tr("סאונד מערכת", "System"), icon: "speaker.wave.2") }
            }

            if recorder.isRecording {
                HStack(spacing: Theme.Space.sm) {
                    Button {
                        Task { await recorder.togglePause() }
                    } label: {
                        Label(
                            recorder.isPaused ? tr("המשך", "Resume") : tr("השהה", "Pause"),
                            systemImage: recorder.isPaused ? "play.fill" : "pause.fill"
                        )
                    }
                    .buttonStyle(.srSecondary)

                    Button {
                        Task { await recorder.stop() }
                    } label: {
                        Label(tr("עצור", "Stop"), systemImage: "stop.fill")
                    }
                    .buttonStyle(.srDestructive)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .srComposer()
        .srAnimated(recorder.isRecording)
    }

    private var teleprompterCard: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm + 2) {
            Button {
                withAnimation(Theme.Motion.spring) {
                    isPrompterExpanded.toggle()
                }
            } label: {
                HStack(spacing: Theme.Space.sm) {
                    Label(tr("טלפרומפטר", "Teleprompter"), systemImage: "text.alignleft")
                        .font(Theme.Typo.heading)
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    if !recorder.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        SRBadge(tr("יש תסריט", "Script ready"), tone: .success)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .rotationEffect(.degrees(isPrompterExpanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isPrompterExpanded {
                Text(tr("גולל אוטומטית בפאנל הצף ליד המצלמה ומוחרג מההקלטה.",
                        "Scrolls in the floating panel near the camera and stays excluded from capture."))
                    .font(Theme.Typo.caption)
                    .foregroundStyle(Theme.textSecondary)

                TextEditor(text: $recorder.script)
                    .font(.system(size: 14))
                    .frame(minHeight: 150, maxHeight: 210)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .srSurface(radius: Theme.Radius.sm, style: .inset)

                HStack {
                    Text(tr("מהירות", "Speed")).font(Theme.Typo.caption).foregroundStyle(Theme.textSecondary)
                    Slider(value: $recorder.prompterSpeed, in: 0.2...4.0)
                }
                HStack {
                    Text(tr("גודל גופן", "Font size")).font(Theme.Typo.caption).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Stepper("\(Int(recorder.prompterFontSize))", value: $recorder.prompterFontSize, in: 16...48, step: 2)
                        .labelsHidden()
                    Text("\(Int(recorder.prompterFontSize)) pt")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                }
                Text(tr("אפשר להגיד בקול: \"קלוד מחק\" כדי לסמן מחיקה אוטומטית בעריכה.",
                        "Say \"Claude delete\" while recording to mark the last sentence for removal."))
                    .font(Theme.Typo.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .srCard()
    }

    private var aiQuickStatusPill: some View {
        Button {
            showAIAuth = true
        } label: {
            HStack(spacing: Theme.Space.md) {
                HStack(spacing: 4) {
                    ForEach(AIProviderKind.allCases) { p in
                        let st = aiAuth.status(for: p)
                        SRStatusDot(tone: st.authenticated ? .success : (st.installed ? .warning : .neutral), size: 7)
                    }
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(tr("\(aiAuth.connectedCount)/4 כלי AI מחוברים", "\(aiAuth.connectedCount)/4 AI tools connected"))
                        .font(Theme.Typo.subheading)
                        .foregroundStyle(Theme.textPrimary)
                    Text(tr("כלי פעיל: ", "Active: ") + L.ltr(aiAuth.selectedProvider.displayName))
                        .font(Theme.Typo.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.forward")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity)
            .srHoverHighlight(radius: Theme.Radius.md)
            .srSurface(radius: Theme.Radius.md, style: .flat)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Helpers

    private func devicePicker(_ title: String, _ icon: String, _ sel: Binding<String>, _ options: [DeviceOption]) -> some View {
        Picker(selection: sel) {
            ForEach(options) { Text($0.name).tag($0.id) }
        } label: {
            Label(title, systemImage: icon)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 92, alignment: .leading)
        }
    }

    private func fitSize(aspect: CGFloat, in container: CGSize) -> CGSize {
        guard container.width > 0, container.height > 0 else { return .zero }
        let w = min(container.width, container.height * aspect)
        let h = w / aspect
        return CGSize(width: w, height: h)
    }

    private func pickBackgroundImage() -> String? {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image]
        p.allowsMultipleSelection = false
        return p.runModal() == .OK ? p.url?.path : nil
    }
}

// MARK: - Live Camera Pipeline Observer View

private struct LiveCameraPreviewView: View {
    @ObservedObject var pipeline: LiveCameraPipeline

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(red: 0.06, green: 0.06, blue: 0.09)
                if pipeline.hasPreview {
                    CameraFrames(pipeline: pipeline)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else if pipeline.idlePaused {
                    VStack(spacing: 8) {
                        Image(systemName: "moon.zzz.fill").font(.title3).foregroundStyle(.secondary)
                        Text(tr("המצלמה מושהית כדי לחסוך משאבים", "Camera paused to save resources"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(tr("מפעיל מצלמה...", "Starting camera..."))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

// MARK: - Shared Gradient Presets

enum GradientSwatches {
    struct Swatch {
        let id: String
        let label: String
        let colors: [Color]
    }

    static var all: [Swatch] {
        [
            Swatch(id: "midnight", label: tr("חצות", "Midnight"), colors: [Color(red: 0.08, green: 0.09, blue: 0.22), Color(red: 0.20, green: 0.10, blue: 0.34)]),
            Swatch(id: "ocean", label: tr("אוקיינוס", "Ocean"), colors: [Color(red: 0.04, green: 0.22, blue: 0.42), Color(red: 0.07, green: 0.45, blue: 0.56)]),
            Swatch(id: "sunset", label: tr("שקיעה", "Sunset"), colors: [Color(red: 0.45, green: 0.12, blue: 0.26), Color(red: 0.80, green: 0.34, blue: 0.18)]),
            Swatch(id: "emerald", label: tr("אזמרגד", "Emerald"), colors: [Color(red: 0.05, green: 0.28, blue: 0.22), Color(red: 0.10, green: 0.48, blue: 0.32)]),
            Swatch(id: "purple", label: tr("סגול", "Purple"), colors: [Color(red: 0.22, green: 0.08, blue: 0.40), Color(red: 0.52, green: 0.16, blue: 0.58)])
        ]
    }
}

// MARK: - Mic level children
// Only these views observe MicMonitor, so level updates never re-render RecordView itself.

private struct MicStartBridge: View {
    @EnvironmentObject var mic: MicMonitor
    let micID: String
    let token: Int

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: token) { _, _ in mic.start(deviceID: micID) }
            .onChange(of: micID) { _, id in mic.start(deviceID: id) }
    }
}

private struct MicCheckCard: View {
    @EnvironmentObject var mic: MicMonitor
    let isRecording: Bool
    let isCapturing: Bool

    var body: some View {
        let hearing = mic.isHearingVoice || mic.level > 0.08
        let dbText = mic.peakDB > -99 ? String(format: "%.0f dB", mic.peakDB) : "-∞ dB"

        return VStack(alignment: .leading, spacing: Theme.Space.sm + 2) {
            HStack(spacing: Theme.Space.sm) {
                SRStatusDot(tone: hearing ? .success : (mic.running ? .warning : .neutral), size: 8, halo: hearing)
                Text(hearing
                     ? tr("מיקרופון קולט אותך היטב!", "Mic active — hearing you!")
                     : (mic.running
                        ? tr("דבר כדי לבדוק מיקרופון", "Speak to check your mic")
                        : tr("מיקרופון לא מחובר", "Microphone inactive")))
                    .font(Theme.Typo.subheading)
                    .foregroundStyle(hearing ? Theme.success : Theme.textPrimary)
                    .lineLimit(2)

                Spacer(minLength: 4)

                Text(dbText)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
                    .environment(\.layoutDirection, .leftToRight)
            }

            LevelMeter(level: mic.level)
                .frame(height: 6)

            HStack {
                Text(mic.deviceName.isEmpty ? tr("ברירת מחדל", "Default") : mic.deviceName)
                    .font(Theme.Typo.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)

                Spacer()

                if isRecording && isCapturing {
                    SRBadge(tr("מקליט אודיו", "CAPTURE ON"), tone: .success)
                }
            }

            Button {
                AVCaptureDevice.showSystemUserInterface(.microphoneModes)
            } label: {
                Label(tr("בידוד קול של אפל (Voice Isolation)", "Apple Voice Isolation"), systemImage: "person.wave.2")
            }
            .buttonStyle(.sr(.ghost, size: .small))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .srCard(padding: Theme.Space.lg, style: .flat, stroke: hearing ? Theme.success.opacity(0.45) : nil)
        .animation(Theme.Motion.hover, value: hearing)
    }
}
