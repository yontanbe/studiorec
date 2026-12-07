import Foundation
import AVFoundation
import ScreenCaptureKit
import AppKit

/// מקליט במקביל מסך, מצלמה ומיקרופון לקבצים נפרדים.
/// השהיה סוגרת חלק והמשך פותח חלק חדש (screen_002.mov וכן הלאה). המנוע מחבר אותם.
@MainActor
final class Recorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var isPaused = false
    @Published var status = ""
    @Published var recordCamera = true
    @Published var recordSystemAudio = false
    @Published var countdown: Int? = nil
    @Published var elapsed: TimeInterval = 0
    @Published var lastSessionURL: URL?
    @Published var flash: String? = nil

    @Published var displays: [DeviceOption] = []
    @Published var cameras: [DeviceOption] = []
    @Published var mics: [DeviceOption] = []
    @Published var displayID = ""
    @Published var cameraID = ""
    @Published var micID = ""

    // טלפרומפטר
    @Published var script: String = UserDefaults.standard.string(forKey: "prompterScript") ?? "" {
        didSet { UserDefaults.standard.set(script, forKey: "prompterScript") }
    }
    @Published var showPrompter = true
    @Published var prompterRunning = false
    @Published var prompterSpeed = 1.2
    @Published var prompterOffset: CGFloat = 0
    @Published var prompterFontSize: CGFloat = 26

    weak var mic: MicMonitor?

    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var camSession: AVCaptureSession?
    private var camOutput: AVCaptureMovieFileOutput?
    private var micSession: AVCaptureSession?
    private var micOutput: AVCaptureAudioFileOutput?
    private var sessionDir: URL?
    private var startedAt: Date?
    private var segStart: Date?
    private var accumulated: TimeInterval = 0
    private var segIndex = 0
    private var markers: [Marker] = []
    private var timer: Timer?
    private let bubble = CameraBubble()
    private let hud = RecordingHUDPanel()

    static var rootDir: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioRec")
    }

    override init() {
        super.init()
        status = tr("מוכן להקלטה", "Ready to record")
    }

    // MARK: מכשירים והרשאות

    func refreshDevices() async {
        let camTypes: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external, .continuityCamera]
        let cams = AVCaptureDevice.DiscoverySession(deviceTypes: camTypes, mediaType: .video, position: .unspecified).devices
        cameras = cams.map { DeviceOption(id: $0.uniqueID, name: $0.localizedName) }
        if cameraID.isEmpty || !cameras.contains(where: { $0.id == cameraID }) {
            cameraID = AVCaptureDevice.default(for: .video)?.uniqueID ?? cameras.first?.id ?? ""
        }

        let micList = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        mics = micList.map { DeviceOption(id: $0.uniqueID, name: $0.localizedName) }
        if micID.isEmpty || !mics.contains(where: { $0.id == micID }) {
            micID = AVCaptureDevice.default(for: .audio)?.uniqueID ?? mics.first?.id ?? ""
        }

        if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
            displays = content.displays.enumerated().map { i, d in
                DeviceOption(id: String(d.displayID), name: tr("מסך", "Display") + " \(i + 1)  \(d.width)×\(d.height)")
            }
            if displayID.isEmpty || !displays.contains(where: { $0.id == displayID }) {
                displayID = displays.first?.id ?? ""
            }
        }
    }

    func requestPermissions() async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        _ = await AVCaptureDevice.requestAccess(for: .video)
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    }

    // MARK: התחלה, השהיה, המשך, עצירה

    func start() async {
        guard !isRecording, countdown == nil else { return }
        await requestPermissions()

        for i in stride(from: 3, through: 1, by: -1) {
            countdown = i
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        countdown = nil

        do {
            sessionDir = try makeSessionDir()
            segIndex = 0
            accumulated = 0
            markers = []
            prompterOffset = 0
            prompterRunning = !script.isEmpty
            try await startSegment()
            startedAt = Date()
            isRecording = true
            isPaused = false
            status = tr("מקליט", "Recording")
            timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            hud.show(recorder: self, mic: mic)
            mainWindow()?.miniaturize(nil)
        } catch {
            status = tr("שגיאה: ", "Error: ") + error.localizedDescription
            await stopDevices()
        }
    }

    func pause() async {
        guard isRecording, !isPaused else { return }
        await stopDevices()
        if let s = segStart { accumulated += Date().timeIntervalSince(s) }
        segStart = nil
        isPaused = true
        prompterRunning = false
        status = tr("מושהה", "Paused")
    }

    func resume() async {
        guard isRecording, isPaused else { return }
        do {
            try await startSegment()
            isPaused = false
            prompterRunning = !script.isEmpty
            status = tr("מקליט", "Recording")
        } catch {
            showFlash(tr("לא הצלחתי להמשיך: ", "Could not resume: ") + error.localizedDescription)
        }
    }

    func togglePause() async {
        if isPaused { await resume() } else { await pause() }
    }

    func stop() async {
        guard isRecording else { return }
        status = tr("שומר", "Saving")
        timer?.invalidate()
        timer = nil
        if !isPaused {
            await stopDevices()
            if let s = segStart { accumulated += Date().timeIntervalSince(s) }
        }
        segStart = nil
        hud.hide()
        if let dir = sessionDir {
            finalizeFiles(in: dir)
            writeMetadata(to: dir)
            lastSessionURL = dir
        }
        isRecording = false
        isPaused = false
        prompterRunning = false
        status = tr("נשמר. ההקלטה מחכה בעורך", "Saved. Your recording is in the editor")
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first(where: { $0.isMiniaturized })?.deminiaturize(nil)
    }

    /// סימון מהפאנל: cut_prev מוחק את המשפט האחרון, mark שם סימנייה.
    func addMarker(_ type: String) {
        guard isRecording else { return }
        markers.append(Marker(type: type, time: elapsed))
        showFlash(type == "cut_prev" ? tr("סומן: המשפט האחרון יימחק", "Marked: last sentence will be cut")
                                     : tr("סימנייה נוספה", "Bookmark added"))
    }

    func showFlash(_ text: String) {
        flash = text
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if self.flash == text { self.flash = nil }
        }
    }

    private func tick() {
        let live = segStart.map { Date().timeIntervalSince($0) } ?? 0
        elapsed = accumulated + live
        if prompterRunning && showPrompter { prompterOffset += CGFloat(prompterSpeed) * 4 }
    }

    private func mainWindow() -> NSWindow? {
        NSApp.windows.first { $0.title == "StudioRec" || $0.identifier?.rawValue.contains("main") == true }
    }

    // MARK: חלקים

    private func makeSessionDir() throws -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let dir = Self.rootDir.appendingPathComponent(f.string(from: Date()))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func startSegment() async throws {
        guard let dir = sessionDir else { return }
        segIndex += 1
        let n = String(format: "%03d", segIndex)
        if recordCamera { try startCamera(to: dir.appendingPathComponent("camera_\(n).mov")) }
        try startMic(to: dir.appendingPathComponent("mic_\(n).wav"))
        try await startScreen(to: dir.appendingPathComponent("screen_\(n).mov"))
        segStart = Date()
    }

    private func startScreen(to url: URL) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { String($0.displayID) == displayID }) ?? content.displays.first else {
            throw NSError(domain: "StudioRec", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("לא נמצא מסך", "No display found")])
        }
        // StudioRec עצמו (פאנל, טלפרומפטר, בועה) לא נכנס להקלטה. הבועה מורכבת בייצוא.
        let mine = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
        let info = SCShareableContent.info(for: filter)

        let cfg = SCStreamConfiguration()
        cfg.width = Int(info.contentRect.width * CGFloat(info.pointPixelScale))
        cfg.height = Int(info.contentRect.height * CGFloat(info.pointPixelScale))
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.queueDepth = 8
        cfg.showsCursor = true
        cfg.capturesAudio = recordSystemAudio
        cfg.sampleRate = 48000
        cfg.channelCount = 2

        let stream = SCStream(filter: filter, configuration: cfg, delegate: nil)
        let outCfg = SCRecordingOutputConfiguration()
        outCfg.outputURL = url
        outCfg.videoCodecType = .hevc
        outCfg.outputFileType = .mov
        let output = SCRecordingOutput(configuration: outCfg, delegate: self)
        try stream.addRecordingOutput(output)
        try await stream.startCapture()
        self.stream = stream
        self.recordingOutput = output
    }

    private func startMic(to url: URL) throws {
        guard let device = AVCaptureDevice(uniqueID: micID) ?? AVCaptureDevice.default(for: .audio) else {
            throw NSError(domain: "StudioRec", code: 2, userInfo: [NSLocalizedDescriptionKey: tr("לא נמצא מיקרופון", "No microphone found")])
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioFileOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw NSError(domain: "StudioRec", code: 3, userInfo: [NSLocalizedDescriptionKey: tr("המיקרופון תפוס", "Microphone is busy")])
        }
        session.addInput(input)
        session.addOutput(output)
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        session.startRunning()
        output.startRecording(to: url, outputFileType: .wav, recordingDelegate: self)
        micSession = session
        micOutput = output
    }

    private func startCamera(to url: URL) throws {
        guard let cam = AVCaptureDevice(uniqueID: cameraID) ?? AVCaptureDevice.default(for: .video) else { return }
        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = session.canSetSessionPreset(.hd1920x1080) ? .hd1920x1080 : .high
        let input = try AVCaptureDeviceInput(device: cam)
        let output = AVCaptureMovieFileOutput()
        if session.canAddInput(input) { session.addInput(input) }
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()
        session.startRunning()
        output.startRecording(to: url, recordingDelegate: self)
        camSession = session
        camOutput = output
        bubble.show(session: session)
    }

    private func stopDevices() async {
        if let s = stream { try? await s.stopCapture() }
        micOutput?.stopRecording()
        camOutput?.stopRecording()
        try? await Task.sleep(nanoseconds: 900_000_000)
        micSession?.stopRunning()
        camSession?.stopRunning()
        bubble.hide()
        stream = nil; recordingOutput = nil
        micSession = nil; micOutput = nil
        camSession = nil; camOutput = nil
    }

    /// הקלטה בלי השהיות: החלק היחיד הופך ישר ל screen.mov וכו'. כמה חלקים: המנוע מחבר.
    private func finalizeFiles(in dir: URL) {
        guard segIndex == 1 else { return }
        let fm = FileManager.default
        for (part, final) in [("screen_001.mov", "screen.mov"), ("camera_001.mov", "camera.mov"), ("mic_001.wav", "mic.wav")] {
            let src = dir.appendingPathComponent(part)
            if fm.fileExists(atPath: src.path) {
                try? fm.moveItem(at: src, to: dir.appendingPathComponent(final))
            }
        }
    }

    private func writeMetadata(to dir: URL) {
        let iso = ISO8601DateFormatter()
        let meta: [String: Any] = [
            "startedAt": iso.string(from: startedAt ?? Date()),
            "stoppedAt": iso.string(from: Date()),
            "segments": segIndex,
            "duration": accumulated,
            "markers": markers.map { ["type": $0.type, "time": $0.time] }
        ]
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted]) {
            try? data.write(to: dir.appendingPathComponent("session.json"))
        }
    }
}

extension Recorder: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                                from connections: [AVCaptureConnection], error: Error?) {}
}

extension Recorder: SCRecordingOutputDelegate {}
