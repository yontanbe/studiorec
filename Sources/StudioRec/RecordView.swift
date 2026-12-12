import SwiftUI
import AVFoundation
import AppKit
import UniformTypeIdentifiers

struct RecordView: View {
    @EnvironmentObject var recorder: Recorder
    @EnvironmentObject var mic: MicMonitor
    @EnvironmentObject var aiAuth: AIAuthManager

    @State private var customPresets: [TemplatePreset] = []
    @State private var isPrompterExpanded = false
    @State private var showAIAuth = false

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
            LinearGradient(
                colors: [
                    Color(red: 0.05, green: 0.06, blue: 0.10),
                    Color(red: 0.11, green: 0.05, blue: 0.11),
                    Color(red: 0.06, green: 0.06, blue: 0.09)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            ScrollView {
                HStack(alignment: .top, spacing: 22) {
                    // עמודה ראשית: תצוגה חיה של המצלמה והתבנית + בורר תבניות + שליטה ברקע חי
                    VStack(alignment: .leading, spacing: 16) {
                        lobbyHeader
                        stagePreviewCard
                        templatePickerStrip
                        liveBackgroundCard
                    }
                    .frame(minWidth: 520, maxWidth: .infinity)

                    // עמודה ימנית/משנית: מקורות, מד מיקרופון חי, הקלטה, טלפרומפטר ו-AI
                    VStack(spacing: 14) {
                        sourcesCard
                        liveMicCheckCard
                        recordControlsCard
                        teleprompterCard
                        aiQuickStatusPill
                    }
                    .frame(width: 350)
                }
                .padding(24)
            }

            if let c = recorder.countdown {
                ZStack {
                    Color.black.opacity(0.45).ignoresSafeArea()
                    Text("\(c)")
                        .font(.system(size: 180, weight: .black, design: .rounded))
                        .foregroundStyle(.white)
                        .shadow(color: .red.opacity(0.5), radius: 28)
                        .transition(.scale.combined(with: .opacity))
                        .id(c)
                }
            }
        }
        .animation(.spring(duration: 0.35), value: recorder.countdown)
        .task {
            customPresets = TemplatePreset.loadCustom()
            await recorder.refreshDevices()
            mic.start(deviceID: recorder.micID)
            recorder.startPreviewIfNeeded()
        }
        .onChange(of: recorder.micID) { _, id in
            mic.start(deviceID: id)
        }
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
        }
        .sheet(isPresented: $showAIAuth) {
            AIAuthSheet()
                .environmentObject(aiAuth)
        }
    }

    // MARK: - Header

    private var lobbyHeader: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 10) {
                    Text("StudioRec")
                        .font(.system(size: 30, weight: .heavy, design: .rounded))
                    Text(recorder.recordScreen
                         ? tr("מצגת ומצלמה", "Slides & Camera")
                         : tr("פודקאסט אולפני", "Podcast Studio"))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.22), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                Text(tr("בדוק את התבנית, המצלמה, הרקע והמיקרופון בזמן אמת לפני הלחיצה על הקלטה.",
                        "Preview your template, live camera, background & mic in real time before hitting record."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    // MARK: - Live Self + Template Stage Preview

    private var stagePreviewCard: some View {
        VStack(spacing: 10) {
            GeometryReader { geo in
                let fitted = fitSize(aspect: stageAspect, in: geo.size)
                liveStageContent(size: fitted)
                    .frame(width: fitted.width, height: fitted.height)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(.white.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
                    .frame(width: geo.size.width, height: geo.size.height)
            }
            .environment(\.layoutDirection, .leftToRight)
            .frame(minHeight: 310, maxHeight: 420)
        }
        .padding(14)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 20))
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(.white.opacity(0.08), lineWidth: 1)
        )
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
                        .fill(recorder.isRecording ? Color.red : Color.green)
                        .frame(width: 7, height: 7)
                    Text(recorder.isRecording ? "REC" : "LIVE")
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                    Text("· \(preset.displayName)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(.black.opacity(0.55), in: Capsule())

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
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(tr("תבנית צילום", "Recording Template"), systemImage: "rectangle.3.group.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(recorder.selectedPreset.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(allPresets) { preset in
                        let selected = recorder.selectedPreset.id == preset.id
                        let theme = StageTheme(rawValue: preset.stageTheme) ?? .midnight
                        Button {
                            recorder.applyPreset(preset)
                        } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(LinearGradient(colors: theme.colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                                        .frame(width: 82, height: 48)
                                    Image(systemName: preset.icon)
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundStyle(.white)
                                }
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(selected ? Color.accentColor : Color.white.opacity(0.12), lineWidth: selected ? 2.5 : 1)
                                )

                                Text(preset.displayName)
                                    .font(.caption2.weight(selected ? .bold : .medium))
                                    .foregroundStyle(selected ? .white : .secondary)
                                    .lineLimit(1)
                            }
                            .padding(6)
                            .background(
                                selected ? Color.accentColor.opacity(0.16) : Color.white.opacity(0.03),
                                in: RoundedRectangle(cornerRadius: 12)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(14)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.08)))
        .disabled(recorder.isRecording)
    }

    // MARK: - Live Background Control Card

    private var liveBackgroundCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(tr("רקע חי במצלמה (Apple Vision)", "Live Camera Background (Apple Vision)"), systemImage: "person.and.background.dotted")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !recorder.recordCamera {
                    Text(tr("המצלמה כבויה", "Camera off"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 8)], spacing: 8) {
                ForEach(BackgroundMode.allCases) { mode in
                    let active = recorder.liveBackground.mode == mode
                    Button {
                        var cfg = recorder.liveBackground
                        cfg.mode = mode
                        recorder.updateLiveBackground(cfg)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: mode.icon)
                                .font(.caption)
                            Text(mode.label)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .padding(.horizontal, 8)
                        .background(
                            active ? Color.accentColor.opacity(0.28) : Color.white.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(active ? Color.accentColor : Color.white.opacity(0.08), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            if recorder.liveBackground.mode == .blur {
                HStack(spacing: 12) {
                    Text(tr("עוצמת טשטוש", "Blur strength"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                        .font(.caption.monospacedDigit())
                        .frame(width: 38, alignment: .trailing)
                }
            }

            if recorder.liveBackground.mode == .gradient {
                HStack(spacing: 10) {
                    Text(tr("פלטת רקע", "Gradient"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                                    .frame(width: 16, height: 16)
                                    .overlay(Circle().stroke(.white, lineWidth: selected ? 2 : 0.5))
                                Text(swatch.label)
                                    .font(.caption2.weight(selected ? .bold : .regular))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(selected ? Color.white.opacity(0.14) : Color.white.opacity(0.05), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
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
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if recorder.liveBackground.imagePath != nil {
                        Button {
                            var cfg = recorder.liveBackground
                            cfg.imagePath = nil
                            recorder.updateLiveBackground(cfg)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }
        }
        .padding(14)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.08)))
        .disabled(!recorder.recordCamera)
    }

    // MARK: - Right Column: Sources, Live Mic, Controls

    private var sourcesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(tr("מקורות הקלטה", "Recording Sources"), systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    Task { await recorder.refreshDevices() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(tr("רענן מכשירים וחלונות", "Refresh devices & windows"))
            }

            Toggle(isOn: $recorder.recordScreen) {
                Label(tr("הקלט מסך / מצגת", "Record screen / slides"), systemImage: "display")
                    .font(.callout)
            }
            .toggleStyle(.switch)

            if recorder.recordScreen {
                devicePicker(tr("מסך", "Display"), "display", $recorder.displayID, recorder.displays)

                Picker(selection: $recorder.selectedWindowID) {
                    Text(tr("כל המסך", "Full Display")).tag("")
                    ForEach(recorder.windows) { w in
                        Text(w.name).tag(w.id)
                    }
                } label: {
                    Label(tr("חלון", "Window"), systemImage: "macwindow")
                        .frame(width: 92, alignment: .leading)
                }
            } else {
                Text(tr("מצב פודקאסט: מצלמה ומיקרופון בלבד.", "Podcast mode: Camera & microphone only."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider().opacity(0.4)

            HStack {
                devicePicker(tr("מצלמה", "Camera"), "video", $recorder.cameraID, recorder.cameras)
                    .disabled(!recorder.recordCamera)
                Toggle("", isOn: $recorder.recordCamera)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            devicePicker(tr("מיקרופון", "Mic"), "mic", $recorder.micID, recorder.mics)

            Toggle(isOn: $recorder.recordSystemAudio) {
                Label(tr("גם סאונד מהמחשב", "System audio"), systemImage: "speaker.wave.2")
                    .font(.callout)
            }
            .toggleStyle(.switch)
        }
        .padding(16)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.08)))
        .disabled(recorder.isRecording)
    }

    private var liveMicCheckCard: some View {
        let hearing = mic.isHearingVoice || mic.level > 0.08
        let dbText = mic.peakDB > -99 ? String(format: "%.0f dB", mic.peakDB) : "-∞ dB"

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ZStack {
                    if hearing {
                        Circle()
                            .fill(Color.green.opacity(0.35))
                            .frame(width: 18, height: 18)
                    }
                    Circle()
                        .fill(hearing ? Color.green : (mic.running ? Color.orange : Color.gray))
                        .frame(width: 10, height: 10)
                }
                Text(hearing
                     ? tr("מיקרופון קולט אותך היטב!", "Mic active — hearing you!")
                     : (mic.running
                        ? tr("דבר כדי לבדוק מיקרופון", "Speak to check your mic")
                        : tr("מיקרופון לא מחובר", "Microphone inactive")))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(hearing ? .green : .primary)

                Spacer()

                Text(dbText)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .environment(\.layoutDirection, .leftToRight)
            }

            LevelMeter(level: mic.level)
                .frame(height: 12)

            HStack {
                Text(mic.deviceName.isEmpty ? tr("ברירת מחדל", "Default") : mic.deviceName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer()

                if recorder.isRecording && recorder.isCapturingMicAudio {
                    Text("CAPTURE ON")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.green.opacity(0.22), in: Capsule())
                        .foregroundStyle(.green)
                }
            }

            Button {
                AVCaptureDevice.showSystemUserInterface(.microphoneModes)
            } label: {
                Label(tr("בידוד קול של אפל (Voice Isolation)", "Apple Voice Isolation"), systemImage: "person.wave.2")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(hearing ? Color.green.opacity(0.08) : Color.black.opacity(0.28))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(hearing ? Color.green.opacity(0.45) : Color.white.opacity(0.1), lineWidth: 1)
        )
        .animation(.easeInOut(duration: 0.18), value: hearing)
    }

    private var recordControlsCard: some View {
        VStack(spacing: 12) {
            Button {
                Task {
                    if recorder.isRecording { await recorder.stop() } else { await recorder.start() }
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(recorder.isRecording ? Color.white : Color.red)
                        .frame(width: 92, height: 92)
                        .shadow(color: .red.opacity(0.55), radius: recorder.isRecording ? 6 : 20)
                    if recorder.isRecording {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(.red)
                            .frame(width: 32, height: 32)
                    } else {
                        Circle()
                            .stroke(.white.opacity(0.85), lineWidth: 3)
                            .frame(width: 78, height: 78)
                    }
                }
            }
            .buttonStyle(.plain)
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .help(tr("התחל או עצור הקלטה  ⇧⌘R", "Start or stop recording  ⇧⌘R"))

            VStack(spacing: 4) {
                Text(recorder.isRecording ? timeString(recorder.elapsed) : recorder.status)
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .foregroundStyle(recorder.isRecording ? .red : .secondary)
                    .multilineTextAlignment(.center)
                if !recorder.isRecording {
                    Text("⇧⌘R")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            if recorder.isRecording {
                HStack(spacing: 10) {
                    Button {
                        Task { await recorder.togglePause() }
                    } label: {
                        Label(
                            recorder.isPaused ? tr("המשך", "Resume") : tr("השהה", "Pause"),
                            systemImage: recorder.isPaused ? "play.fill" : "pause.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)

                    Button {
                        Task { await recorder.stop() }
                    } label: {
                        Label(tr("עצור", "Stop"), systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.08)))
    }

    private var teleprompterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isPrompterExpanded.toggle()
                }
            } label: {
                HStack {
                    Label(tr("טלפרומפטר", "Teleprompter"), systemImage: "text.alignleft")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if !recorder.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(tr("יש תסריט", "Script ready"))
                            .font(.caption2)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.white.opacity(0.1), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: isPrompterExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isPrompterExpanded {
                Text(tr("גולל אוטומטית בפאנל הצף ליד המצלמה ומוחרג מההקלטה.",
                        "Scrolls in the floating panel near the camera and stays excluded from capture."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                TextEditor(text: $recorder.script)
                    .font(.system(size: 14))
                    .frame(minHeight: 150, maxHeight: 210)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))

                HStack {
                    Text(tr("מהירות", "Speed")).font(.caption)
                    Slider(value: $recorder.prompterSpeed, in: 0.2...4.0)
                }
                HStack {
                    Text(tr("גודל גופן", "Font size")).font(.caption)
                    Spacer()
                    Stepper("\(Int(recorder.prompterFontSize))", value: $recorder.prompterFontSize, in: 16...48, step: 2)
                        .labelsHidden()
                    Text("\(Int(recorder.prompterFontSize)) pt")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(tr("אפשר להגיד בקול: \"קלוד מחק\" כדי לסמן מחיקה אוטומטית בעריכה.",
                        "Say \"Claude delete\" while recording to mark the last sentence for removal."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.08)))
    }

    private var aiQuickStatusPill: some View {
        Button {
            showAIAuth = true
        } label: {
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    ForEach(AIProviderKind.allCases) { p in
                        let st = aiAuth.status(for: p)
                        Circle()
                            .fill(st.authenticated ? Color.green : (st.installed ? Color.orange : Color.gray.opacity(0.5)))
                            .frame(width: 7, height: 7)
                    }
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(tr("\(aiAuth.connectedCount)/4 כלי AI מחוברים", "\(aiAuth.connectedCount)/4 AI tools connected"))
                        .font(.caption.weight(.semibold))
                    Text(tr("כלי פעיל: ", "Active: ") + aiAuth.selectedProvider.displayName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Helpers

    private func devicePicker(_ title: String, _ icon: String, _ sel: Binding<String>, _ options: [DeviceOption]) -> some View {
        Picker(selection: sel) {
            ForEach(options) { Text($0.name).tag($0.id) }
        } label: {
            Label(title, systemImage: icon)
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
                if let cg = pipeline.previewImage {
                    Image(decorative: cg, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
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
