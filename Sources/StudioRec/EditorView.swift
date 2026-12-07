import SwiftUI
import AVFoundation
import AppKit
import UniformTypeIdentifiers

// MARK: נגן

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

/// מסך ומיקרופון בנגן אחד, מצלמה בנגן מסונכרן. דילוג אוטומטי על קטעים שנחתכו.
@MainActor
final class PreviewModel: ObservableObject {
    let main = AVPlayer()
    let cam = AVPlayer()
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var playing = false
    var cuts: [Cut] = []
    var trimStart = 0.0
    var trimEnd: Double?
    private var observer: Any?

    func load(_ s: RecSession, useBackground: Bool) async {
        pause()
        let comp = AVMutableComposition()
        let screen = AVURLAsset(url: s.file("screen.mov"))
        let audio = AVURLAsset(url: s.has("mic_clean.wav") ? s.file("mic_clean.wav") : s.file("mic.wav"))
        var dur = 0.0
        do {
            if s.has("screen.mov"), let v = try await screen.loadTracks(withMediaType: .video).first {
                let vd = try await screen.load(.duration)
                let t = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                try t?.insertTimeRange(CMTimeRange(start: .zero, duration: vd), of: v, at: .zero)
                dur = max(dur, vd.seconds)
            }
            if (s.has("mic.wav") || s.has("mic_clean.wav")), let a = try await audio.loadTracks(withMediaType: .audio).first {
                let ad = try await audio.load(.duration)
                let t = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                try t?.insertTimeRange(CMTimeRange(start: .zero, duration: ad), of: a, at: .zero)
                dur = max(dur, ad.seconds)
            }
        } catch {
            print("preview load error", error)
        }
        duration = dur
        main.replaceCurrentItem(with: AVPlayerItem(asset: comp))
        let camFile = (useBackground && s.has("camera_bg.mov")) ? "camera_bg.mov" : "camera.mov"
        if s.has(camFile) {
            cam.replaceCurrentItem(with: AVPlayerItem(url: s.file(camFile)))
            cam.isMuted = true
        } else {
            cam.replaceCurrentItem(with: nil)
        }
        if let o = observer { main.removeTimeObserver(o) }
        observer = main.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        seek(max(time, trimStart))
    }

    private func tick(_ t: Double) {
        time = t
        guard playing else { return }
        if t < trimStart - 0.05 {
            seek(trimStart)
        } else if let c = cuts.first(where: { t >= $0.start && t < $0.end - 0.03 }) {
            seek(c.end)
        } else if let e = trimEnd, t >= e {
            pause()
        } else if duration > 0, t >= duration - 0.05 {
            pause()
        }
    }

    func seek(_ t: Double) {
        let ct = CMTime(seconds: max(0, t), preferredTimescale: 600)
        main.seek(to: ct, toleranceBefore: .zero, toleranceAfter: .zero)
        cam.seek(to: ct, toleranceBefore: .zero, toleranceAfter: .zero)
        time = t
    }

    func toggle() {
        if playing { pause() } else {
            cam.seek(to: main.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
            main.play()
            cam.play()
            playing = true
        }
    }

    func pause() {
        main.pause()
        cam.pause()
        playing = false
    }
}

// MARK: העורך

struct EditorView: View {
    let session: RecSession
    @EnvironmentObject var engine: EngineRunner
    @StateObject private var preview = PreviewModel()
    @State private var edit = EditState()
    @State private var segments: [Segment] = []
    @State private var markIn: Double? = nil
    @State private var loaded = false
    @State private var claudeInstruction = ""
    @State private var showLog = false

    private var hasCam: Bool { session.has("camera.mov") }

    var body: some View {
        HSplitView {
            VStack(spacing: 12) {
                header
                stage
                transport
                TimelineBar(duration: preview.duration, time: preview.time, edit: edit,
                            segments: segments, markers: session.markers, markIn: markIn) { preview.seek($0) }
                claudeBar
            }
            .padding(16)
            .frame(minWidth: 560, maxWidth: .infinity)

            transcriptPanel.frame(minWidth: 280, idealWidth: 340, maxWidth: 460)
            inspector.frame(minWidth: 280, idealWidth: 310, maxWidth: 380)
        }
        .task {
            edit = EditState.load(session)
            segments = Segments.load(session)
            syncPreviewState()
            loaded = true
            if session.needsPrepare {
                engine.run("prepare", session: session)
            } else {
                await preview.load(session, useBackground: edit.background != "none")
            }
        }
        .onChange(of: edit) { _, e in
            guard loaded else { return }
            e.save(session)
            syncPreviewState()
        }
        .onChange(of: engine.running) { _, running in
            guard !running else { return }
            loaded = false
            edit = EditState.load(session)
            segments = Segments.load(session)
            syncPreviewState()
            loaded = true
            Task { await preview.load(session, useBackground: edit.background != "none") }
        }
        .onDisappear { preview.pause() }
    }

    private func syncPreviewState() {
        preview.cuts = edit.cuts
        preview.trimStart = edit.trimStart
        preview.trimEnd = edit.trimEnd
    }

    // MARK: כותרת

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title).font(.title2.bold())
                Text(statusLine).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([session.url])
            } label: { Label(tr("תיקייה", "Folder"), systemImage: "folder") }
        }
    }

    private var statusLine: String {
        var parts = [tr("מסך", "Screen")]
        if hasCam { parts.append(tr("מצלמה", "Camera")) }
        parts.append(tr("מיקרופון", "Mic"))
        if session.has("mic_clean.wav") { parts.append(tr("סאונד אולפן", "Studio audio")) }
        if !segments.isEmpty { parts.append(tr("תמלול", "Transcript")) }
        if !edit.cuts.isEmpty { parts.append(tr("\(edit.cuts.count) חיתוכים", "\(edit.cuts.count) cuts")) }
        if session.has("final.mp4") { parts.append(tr("סרטון מוכן", "Video ready")) }
        return parts.joined(separator: " · ")
    }

    // MARK: במה

    private var stageAspect: CGFloat { edit.layout == "split" ? 9.0 / 16.0 : 16.0 / 9.0 }

    private var stage: some View {
        GeometryReader { geo in
            let size = fit(stageAspect, in: geo.size)
            stageContent(size)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.08)))
                .frame(width: geo.size.width, height: geo.size.height)
        }
        .environment(\.layoutDirection, .leftToRight)
        .frame(minHeight: 340)
    }

    @ViewBuilder
    private func stageContent(_ size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Color(red: 0.06, green: 0.06, blue: 0.08)
            switch edit.layout {
            case "podcast":
                PlayerView(player: hasCam ? preview.cam : preview.main, fill: hasCam)
            case "split":
                VStack(spacing: 0) {
                    PlayerView(player: preview.main).frame(height: size.height / 2)
                    PlayerView(player: preview.cam, fill: true).frame(height: size.height / 2)
                }
            case "side":
                HStack(spacing: 0) {
                    PlayerView(player: preview.main).frame(width: size.width / 2)
                    PlayerView(player: preview.cam, fill: true).frame(width: size.width / 2)
                }
            case "screen":
                PlayerView(player: preview.main)
            default:
                PlayerView(player: preview.main)
                if hasCam {
                    let d = edit.camSize * size.height
                    PlayerView(player: preview.cam, fill: true)
                        .frame(width: d, height: d)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(.white, lineWidth: 3))
                        .shadow(radius: 10)
                        .position(x: edit.camX * size.width, y: edit.camY * size.height)
                        .gesture(
                            DragGesture(coordinateSpace: .named("stage")).onChanged { v in
                                edit.camX = min(max(v.location.x / size.width, 0.05), 0.95)
                                edit.camY = min(max(v.location.y / size.height, 0.05), 0.95)
                            }
                        )
                        .help(tr("גרור את הבועה", "Drag the bubble"))
                }
            }
            if let path = edit.logo, let img = NSImage(contentsOfFile: path) {
                logoView(img, size)
            }
            if edit.captions, let text = currentCaption {
                CaptionPreview(text: text, style: edit.captionStyle, scale: size.height / 1080)
                    .frame(width: size.width * 0.9)
                    .position(x: size.width / 2, y: size.height * (edit.layout == "split" ? 0.86 : 0.88))
                    .allowsHitTesting(false)
            }
        }
        .coordinateSpace(name: "stage")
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
        let w = min(s.width, s.height * aspect)
        return CGSize(width: w, height: w / aspect)
    }

    private var currentIndex: Int? {
        segments.firstIndex { preview.time >= $0.start && preview.time < $0.end }
    }

    private var currentCaption: String? {
        guard let i = currentIndex, !isCut(segments[i]) else { return nil }
        return segments[i].text
    }

    // MARK: שליטה

    private var transport: some View {
        HStack(spacing: 10) {
            Button { preview.toggle() } label: {
                Image(systemName: preview.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 30))
            }
            .buttonStyle(.borderless)

            Text("\(timeString(preview.time)) / \(timeString(preview.duration))")
                .monospacedDigit()
                .environment(\.layoutDirection, .leftToRight)

            Spacer()

            Button(tr("התחלה כאן", "Start here")) { edit.trimStart = preview.time }
            Button(tr("סוף כאן", "End here")) { edit.trimEnd = preview.time }
            if let m = markIn {
                Button(tr("חתוך עד כאן", "Cut to here")) {
                    addCut(m, preview.time)
                    markIn = nil
                }
                .tint(.red)
                .buttonStyle(.borderedProminent)
            } else {
                Button(tr("סמן חיתוך", "Mark cut")) { markIn = preview.time }
            }
            Menu(tr("אפס", "Reset")) {
                Button(tr("רק חיתוכים ידניים", "Manual cuts only")) { edit.cuts.removeAll { $0.source == nil } }
                Button(tr("חיתוכים של Claude", "Claude cuts")) { edit.cuts.removeAll { $0.source?.hasPrefix("claude") == true } }
                Button(tr("הכל, כולל התחלה וסוף", "Everything incl. start and end")) {
                    edit.cuts = []
                    edit.trimStart = 0
                    edit.trimEnd = nil
                    markIn = nil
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

    // MARK: עריכה עם Claude

    private var claudeBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "sparkles").foregroundStyle(.orange)
                Text(tr("עריכה עם Claude", "Edit with Claude")).font(.headline)
                Spacer()
                Text(tr("רץ על Claude Code במחשב שלך", "Runs on Claude Code on your Mac")).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                TextField(tr("למשל: תמחק את החלק על המחיר, תוריד גמגומים, תקצר את הפתיחה",
                             "e.g. remove the part about pricing, drop the stumbles, tighten the intro"),
                          text: $claudeInstruction, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...3)
                    .onSubmit(runClaude)
                Button(tr("בצע", "Apply"), action: runClaude)
                    .buttonStyle(.borderedProminent)
                    .disabled(claudeInstruction.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            HStack {
                Button {
                    engine.run("claude", session: session, args: ["--auto"])
                } label: { Label(tr("ניקוי אוטומטי: טייקים חוזרים, גמגומים, מילוי", "Auto clean: retakes, stumbles, filler"), systemImage: "wand.and.stars") }
                Toggle(tr("פקודות קוליות (קלוד מחק)", "Voice commands (Claude delete)"), isOn: $edit.voiceCommands)
                    .toggleStyle(.checkbox)
                Spacer()
                if segments.isEmpty {
                    Text(tr("צריך תמלול קודם", "Needs a transcript first")).font(.caption).foregroundStyle(.orange)
                }
            }
            .font(.callout)
        }
        .padding(12)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .disabled(engine.running || segments.isEmpty)
    }

    private func runClaude() {
        let text = claudeInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        engine.run("claude", session: session, args: ["--instruction", text])
        claudeInstruction = ""
    }

    // MARK: תמלול

    private var transcriptPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tr("תמלול", "Transcript")).font(.headline)
                Spacer()
                Text(tr("\(segments.count) קטעים", "\(segments.count) segments")).font(.caption).foregroundStyle(.secondary)
            }
            Text(tr("לחץ על זמן כדי לקפוץ. מספריים מוחקים קטע. אפשר לתקן טקסט והכתוביות יתעדכנו.",
                    "Click a time to jump. Scissors cut a segment. Edit text and captions update."))
                .font(.caption2)
                .foregroundStyle(.secondary)

            if segments.isEmpty {
                ContentUnavailableView(tr("אין עדיין תמלול", "No transcript yet"), systemImage: "text.bubble",
                                       description: Text(tr("לחץ תמלל בחלונית הפעולות", "Click Transcribe in Actions")))
            } else {
                ScrollViewReader { proxy in
                    List {
                        ForEach(segments.indices, id: \.self) { i in
                            row(i).id(i)
                        }
                    }
                    .listStyle(.plain)
                    .onChange(of: currentIndex) { _, idx in
                        if preview.playing, let idx { withAnimation { proxy.scrollTo(idx, anchor: .center) } }
                    }
                }
            }
        }
        .padding(12)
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
            if let c = cut, let src = c.source {
                Text(sourceLabel(src)).font(.system(size: 9)).padding(.horizontal, 4)
                    .background(.orange.opacity(0.25), in: Capsule())
            }
            Button { toggleCut(s) } label: {
                Image(systemName: cut != nil ? "arrow.uturn.backward" : "scissors")
            }
            .buttonStyle(.borderless)
            .help(cut != nil ? tr("החזר את הקטע", "Restore segment") : tr("מחק את הקטע", "Cut segment"))
        }
        .padding(.vertical, 3)
        .listRowBackground(active ? Color.accentColor.opacity(0.2) : Color.clear)
    }

    private func sourceLabel(_ s: String) -> String {
        switch s {
        case "voice": return tr("קול", "voice")
        case "marker": return tr("פאנל", "panel")
        case "claude", "claude-auto": return "Claude"
        default: return s
        }
    }

    private func cutFor(_ s: Segment) -> Cut? {
        edit.cuts.first { $0.start <= s.start + 0.05 && $0.end >= s.end - 0.05 }
    }

    private func isCut(_ s: Segment) -> Bool { cutFor(s) != nil }

    private func toggleCut(_ s: Segment) {
        if let c = cutFor(s), let idx = edit.cuts.firstIndex(of: c) {
            edit.cuts.remove(at: idx)
        } else {
            addCut(s.start, s.end)
        }
    }

    // MARK: הגדרות ופעולות

    private let templates: [(id: String, he: String, en: String, icon: String)] = [
        ("loom", "עיגול", "Bubble", "circle.circle"),
        ("side", "חצי חצי", "Half and half", "rectangle.split.2x1"),
        ("split", "מפוצל 9:16", "Vertical 9:16", "rectangle.split.1x2"),
        ("podcast", "פודקאסט", "Podcast", "person.crop.rectangle"),
        ("screen", "רק מסך", "Screen only", "display")
    ]

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                card(tr("תבנית", "Template")) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 80))], spacing: 8) {
                        ForEach(templates, id: \.id) { t in
                            Button { edit.layout = t.id } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: t.icon).font(.title3)
                                    Text(tr(t.he, t.en)).font(.caption2)
                                }
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .background(edit.layout == t.id ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.06),
                                            in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if edit.layout == "loom" && hasCam {
                        Text(tr("גודל העיגול", "Bubble size")).font(.caption)
                        Slider(value: $edit.camSize, in: 0.12...0.5)
                        HStack {
                            Text(tr("מיקום", "Position")).font(.caption)
                            Spacer()
                            posButton("arrow.down.left", 0.14, 0.78)
                            posButton("arrow.down", 0.5, 0.78)
                            posButton("arrow.down.right", 0.86, 0.78)
                            posButton("arrow.up.right", 0.86, 0.22)
                        }
                    }
                }

                card(tr("רקע מאחוריך", "Background behind you")) {
                    Picker("", selection: $edit.background) {
                        Text(tr("רגיל", "None")).tag("none")
                        Text(tr("טשטוש", "Blur")).tag("blur")
                        Text(tr("תמונה", "Image")).tag("image")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    if edit.background == "image" {
                        Button(edit.backgroundImage == nil ? tr("בחר תמונת רקע", "Choose background image")
                                                           : URL(fileURLWithPath: edit.backgroundImage!).lastPathComponent) {
                            if let p = pickFile([.image]) { edit.backgroundImage = p }
                        }
                    }
                    if edit.background != "none" {
                        Text(tr("מחושב בייצוא עם Vision של אפל, מקומית", "Processed on export with Apple Vision, locally"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }

                card(tr("לוגו", "Logo")) {
                    HStack {
                        Button(edit.logo == nil ? tr("הוסף לוגו (PNG שקוף)", "Add logo (transparent PNG)")
                                                : URL(fileURLWithPath: edit.logo!).lastPathComponent) {
                            if let p = pickFile([.png, .image]) { edit.logo = p }
                        }
                        if edit.logo != nil {
                            Button { edit.logo = nil } label: { Image(systemName: "xmark.circle") }.buttonStyle(.borderless)
                        }
                    }
                    if edit.logo != nil {
                        Picker(tr("פינה", "Corner"), selection: $edit.logoPos) {
                            Text("↖").tag("tl"); Text("↗").tag("tr"); Text("↙").tag("bl"); Text("↘").tag("br")
                        }
                        .pickerStyle(.segmented)
                        Text(tr("גודל", "Size")).font(.caption)
                        Slider(value: $edit.logoSize, in: 0.05...0.3)
                        Text(tr("שקיפות", "Opacity")).font(.caption)
                        Slider(value: $edit.logoOpacity, in: 0.2...1)
                    }
                }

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

                card(tr("סאונד ועריכה", "Audio and editing")) {
                    Toggle(tr("סאונד פודקאסט אולפני", "Studio podcast sound"), isOn: $edit.enhance)
                    Toggle(tr("הסרת שתיקות ארוכות", "Remove long silences"), isOn: $edit.removeSilence)
                    Toggle(tr("ניקוי אוטומטי של Claude בכל ייצוא", "Claude auto clean on every export"), isOn: $edit.claudeAuto)
                    if edit.trimStart > 0 {
                        Text(tr("השקט בהתחלה נחתך: \(String(format: "%.1f", edit.trimStart)) שניות",
                                "Leading silence trimmed: \(String(format: "%.1f", edit.trimStart))s"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                card(tr("פעולות", "Actions")) {
                    Button {
                        engine.run("all", session: session, edit: edit)
                    } label: {
                        Label(tr("הכל בלחיצה: נקה, תמלל, ערוך, ייצא", "One click: clean, transcribe, edit, export"),
                              systemImage: "wand.and.stars")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    HStack {
                        Button(tr("נקה סאונד", "Clean audio")) { engine.run("enhance", session: session) }
                        Button(tr("תמלל", "Transcribe")) { engine.run("transcribe", session: session) }
                        Button(tr("ייצא", "Export")) { engine.run("render", session: session, edit: edit) }
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(engine.running)

                if engine.running || !engine.log.isEmpty {
                    card(tr("מצב", "Status")) {
                        HStack {
                            if engine.running { ProgressView().controlSize(.small) }
                            Text(engine.step)
                            Spacer()
                            Button(showLog ? tr("הסתר", "Hide") : tr("לוג", "Log")) { showLog.toggle() }
                                .buttonStyle(.borderless).font(.caption)
                        }
                        if showLog || !engine.lastOK {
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

                if session.has("final.mp4") && !engine.running {
                    card(tr("סרטון מוכן", "Video ready")) {
                        Button {
                            NSWorkspace.shared.open(session.file("final.mp4"))
                        } label: { Label(tr("פתח סרטון", "Open video"), systemImage: "play.rectangle.fill").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        Button(tr("הצג בפיינדר", "Show in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([session.file("final.mp4")])
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    private func posButton(_ icon: String, _ x: Double, _ y: Double) -> some View {
        Button { edit.camX = x; edit.camY = y } label: { Image(systemName: icon) }
            .buttonStyle(.bordered)
            .controlSize(.small)
    }

    private func pickFile(_ types: [UTType]) -> String? {
        let p = NSOpenPanel()
        p.allowedContentTypes = types
        p.allowsMultipleSelection = false
        return p.runModal() == .OK ? p.url?.path : nil
    }

    private func card<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: תצוגת כתוביות

struct CaptionPreview: View {
    let text: String
    let style: String
    let scale: CGFloat

    var body: some View {
        let t = Text(text)
            .font(.system(size: 56 * scale, weight: .heavy))
            .multilineTextAlignment(.center)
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

// MARK: ציר זמן

struct TimelineBar: View {
    let duration: Double
    let time: Double
    let edit: EditState
    let segments: [Segment]
    let markers: [Marker]
    let markIn: Double?
    let onSeek: (Double) -> Void

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let x: (Double) -> CGFloat = { t in duration > 0 ? CGFloat(t / duration) * w : 0 }
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08))
                ForEach(Array(segments.enumerated()), id: \.offset) { _, s in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.accentColor.opacity(0.4))
                        .frame(width: max(1, x(s.end) - x(s.start)), height: 16)
                        .offset(x: x(s.start))
                }
                Rectangle().fill(.black.opacity(0.65)).frame(width: x(edit.trimStart))
                if let e = edit.trimEnd {
                    Rectangle().fill(.black.opacity(0.65)).frame(width: max(0, w - x(e))).offset(x: x(e))
                }
                ForEach(edit.cuts, id: \.self) { c in
                    Rectangle().fill((c.source?.hasPrefix("claude") == true ? Color.orange : Color.red).opacity(0.55))
                        .frame(width: max(2, x(c.end) - x(c.start)))
                        .offset(x: x(c.start))
                }
                ForEach(Array(markers.enumerated()), id: \.offset) { _, m in
                    Image(systemName: m.type == "cut_prev" ? "scissors" : "bookmark.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.yellow)
                        .offset(x: x(m.time) - 5, y: -14)
                }
                if let m = markIn {
                    Rectangle().fill(.yellow).frame(width: 2).offset(x: x(m))
                }
                Rectangle().fill(.white).frame(width: 2).offset(x: x(time))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                guard w > 0 else { return }
                onSeek(max(0, min(duration, Double(v.location.x / w) * duration)))
            })
        }
        .frame(height: 44)
        .padding(.top, 10)
        .environment(\.layoutDirection, .leftToRight)
    }
}
