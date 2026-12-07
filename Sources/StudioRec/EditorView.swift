import SwiftUI
import AVFoundation
import AppKit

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
    var trimEnd: Double?
    private var observer: Any?

    func load(_ s: RecSession) async {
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
            if let a = try await audio.loadTracks(withMediaType: .audio).first {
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
        if s.has("camera.mov") {
            cam.replaceCurrentItem(with: AVPlayerItem(url: s.file("camera.mov")))
            cam.isMuted = true
        } else {
            cam.replaceCurrentItem(with: nil)
        }
        if let o = observer { main.removeTimeObserver(o) }
        observer = main.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        seek(time)
    }

    private func tick(_ t: Double) {
        time = t
        guard playing else { return }
        if let c = cuts.first(where: { t >= $0.start && t < $0.end - 0.03 }) {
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

    private var hasCam: Bool { session.has("camera.mov") }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 12) {
                header
                stage
                transport
                TimelineBar(duration: preview.duration, time: preview.time, edit: edit,
                            segments: segments, markIn: markIn) { preview.seek($0) }
            }
            .padding(16)
            .frame(maxWidth: .infinity)

            Divider()
            transcriptPanel.frame(width: 320)
            Divider()
            inspector.frame(width: 290)
        }
        .task {
            edit = EditState.load(session)
            segments = Segments.load(session)
            preview.cuts = edit.cuts
            preview.trimEnd = edit.trimEnd
            loaded = true
            await preview.load(session)
        }
        .onChange(of: edit) { _, e in
            guard loaded else { return }
            e.save(session)
            preview.cuts = e.cuts
            preview.trimEnd = e.trimEnd
        }
        .onChange(of: engine.running) { _, running in
            guard !running else { return }
            segments = Segments.load(session)
            Task { await preview.load(session) }
        }
        .onDisappear { preview.pause() }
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
            } label: { Label("תיקייה", systemImage: "folder") }
        }
    }

    private var statusLine: String {
        var parts = ["מסך"]
        if hasCam { parts.append("מצלמה") }
        parts.append("מיקרופון")
        if session.has("mic_clean.wav") { parts.append("סאונד נקי") }
        if !segments.isEmpty { parts.append("תמלול") }
        if session.has("final.mp4") { parts.append("סרטון מוכן") }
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
        .frame(minHeight: 320)
    }

    @ViewBuilder
    private func stageContent(_ size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Color.black
            switch edit.layout {
            case "podcast":
                PlayerView(player: hasCam ? preview.cam : preview.main, fill: hasCam)
            case "split":
                VStack(spacing: 0) {
                    PlayerView(player: preview.main).frame(height: size.height / 2)
                    PlayerView(player: preview.cam, fill: true).frame(height: size.height / 2)
                }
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
                        .help("גרור את הבועה למקום שאתה רוצה")
                }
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

    private func fit(_ aspect: CGFloat, in s: CGSize) -> CGSize {
        let w = min(s.width, s.height * aspect)
        return CGSize(width: w, height: w / aspect)
    }

    private var currentIndex: Int? {
        segments.firstIndex { preview.time >= $0.start && preview.time < $0.end }
    }

    private var currentCaption: String? {
        guard let i = currentIndex else { return nil }
        return segments[i].text
    }

    // MARK: שליטה

    private var transport: some View {
        HStack(spacing: 12) {
            Button { preview.toggle() } label: {
                Image(systemName: preview.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 30))
            }
            .buttonStyle(.borderless)

            Text("\(timeString(preview.time)) / \(timeString(preview.duration))")
                .monospacedDigit()
                .environment(\.layoutDirection, .leftToRight)

            Spacer()

            Button("התחלה כאן") { edit.trimStart = preview.time }
            Button("סוף כאן") { edit.trimEnd = preview.time }
            if let m = markIn {
                Button("חתוך עד כאן") {
                    addCut(m, preview.time)
                    markIn = nil
                }
                .tint(.red)
                .buttonStyle(.borderedProminent)
            } else {
                Button("סמן חיתוך") { markIn = preview.time }
            }
            Button("אפס") {
                edit.cuts = []
                edit.trimStart = 0
                edit.trimEnd = nil
                markIn = nil
            }
        }
    }

    private func addCut(_ a: Double, _ b: Double) {
        let s = min(a, b), e = max(a, b)
        guard e - s > 0.05 else { return }
        edit.cuts.append(Cut(start: s, end: e))
        edit.cuts.sort { $0.start < $1.start }
    }

    // MARK: תמלול

    private var transcriptPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("תמלול").font(.headline)
                Spacer()
                Text("\(segments.count) קטעים").font(.caption).foregroundStyle(.secondary)
            }
            Text("לחץ על זמן כדי לקפוץ. מספריים מוחקים קטע מהסרטון. אפשר לתקן טקסט והכתוביות יתעדכנו.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if segments.isEmpty {
                ContentUnavailableView("אין עדיין תמלול", systemImage: "text.bubble",
                                       description: Text("לחץ תמלל בחלונית הפעולות"))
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
        let cut = isCut(s)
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
                .strikethrough(cut)
                .foregroundStyle(cut ? .secondary : .primary)
            Button { toggleCut(s) } label: {
                Image(systemName: cut ? "arrow.uturn.backward" : "scissors")
            }
            .buttonStyle(.borderless)
            .help(cut ? "החזר את הקטע" : "מחק את הקטע מהסרטון")
        }
        .padding(.vertical, 3)
        .listRowBackground(active ? Color.accentColor.opacity(0.2) : Color.clear)
    }

    private func covers(_ c: Cut, _ s: Segment) -> Bool {
        c.start <= s.start + 0.01 && c.end >= s.end - 0.01
    }

    private func isCut(_ s: Segment) -> Bool { edit.cuts.contains { covers($0, s) } }

    private func toggleCut(_ s: Segment) {
        if let idx = edit.cuts.firstIndex(where: { covers($0, s) }) {
            edit.cuts.remove(at: idx)
        } else {
            addCut(s.start, s.end)
        }
    }

    // MARK: הגדרות ופעולות

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                card("פריסה") {
                    Picker("", selection: $edit.layout) {
                        Text("בועה").tag("loom")
                        Text("פודקאסט").tag("podcast")
                        Text("מפוצל 9:16").tag("split")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    if edit.layout == "loom" && hasCam {
                        Text("גודל הבועה").font(.caption)
                        Slider(value: $edit.camSize, in: 0.12...0.5)
                    }
                }

                card("כתוביות") {
                    Toggle("לצרוב כתוביות", isOn: $edit.captions)
                    Picker("סגנון", selection: $edit.captionStyle) {
                        Text("גרפיטי").tag("graffiti")
                        Text("קופסה").tag("box")
                        Text("נקי").tag("clean")
                    }
                    .pickerStyle(.segmented)
                    Picker("שפה", selection: $edit.lang) {
                        Text("עברית").tag("he")
                        Text("English").tag("en")
                    }
                    .pickerStyle(.segmented)
                }

                card("סאונד ועריכה") {
                    Toggle("ניקוי סאונד לרמת אולפן", isOn: $edit.enhance)
                    Toggle("הסרת שתיקות ארוכות", isOn: $edit.removeSilence)
                    if !edit.cuts.isEmpty {
                        Text("\(edit.cuts.count) חיתוכים ידניים").font(.caption).foregroundStyle(.secondary)
                    }
                }

                card("פעולות") {
                    Button {
                        engine.run("all", session: session)
                    } label: {
                        Label("הכל בלחיצה: נקה, תמלל, ייצא", systemImage: "wand.and.stars")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    HStack {
                        Button("נקה סאונד") { engine.run("enhance", session: session) }
                        Button("תמלל") { engine.run("transcribe", session: session) }
                        Button("ייצא") { engine.run("render", session: session) }
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(engine.running)

                if engine.running || !engine.log.isEmpty {
                    card("מצב") {
                        HStack {
                            if engine.running { ProgressView().controlSize(.small) }
                            Text(engine.step)
                        }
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

                if session.has("final.mp4") && !engine.running {
                    card("סרטון מוכן") {
                        Button {
                            NSWorkspace.shared.open(session.file("final.mp4"))
                        } label: { Label("פתח סרטון", systemImage: "play.rectangle.fill").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        Button("הצג בפיינדר") {
                            NSWorkspace.shared.activateFileViewerSelecting([session.file("final.mp4")])
                        }
                    }
                }
            }
            .padding(14)
        }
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
                    Rectangle().fill(Color.red.opacity(0.55))
                        .frame(width: max(2, x(c.end) - x(c.start)))
                        .offset(x: x(c.start))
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
        .environment(\.layoutDirection, .leftToRight)
    }
}
