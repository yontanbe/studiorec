import Foundation
import AVFoundation
import ScreenCaptureKit
import AppKit

/// מקליט במקביל שלושה ערוצים נפרדים לתיקייה אחת: מסך, מצלמה, מיקרופון.
@MainActor
final class Recorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var status = "מוכן להקלטה"
    @Published var recordCamera = true
    @Published var recordSystemAudio = false
    @Published var countdown: Int? = nil
    @Published var elapsed: TimeInterval = 0
    @Published var lastSessionURL: URL?

    @Published var displays: [DeviceOption] = []
    @Published var cameras: [DeviceOption] = []
    @Published var mics: [DeviceOption] = []
    @Published var displayID = ""
    @Published var cameraID = ""
    @Published var micID = ""

    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var camSession: AVCaptureSession?
    private var camOutput: AVCaptureMovieFileOutput?
    private var micSession: AVCaptureSession?
    private var micOutput: AVCaptureAudioFileOutput?
    private var sessionDir: URL?
    private var startedAt: Date?
    private var timer: Timer?
    private let bubble = CameraBubble()

    static var rootDir: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioRec")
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
                DeviceOption(id: String(d.displayID), name: "מסך \(i + 1)  \(d.width)×\(d.height)")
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

    // MARK: התחלה

    func start() async {
        guard !isRecording, countdown == nil else { return }
        await requestPermissions()

        for i in stride(from: 3, through: 1, by: -1) {
            countdown = i
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        countdown = nil

        do {
            let dir = try makeSessionDir()
            sessionDir = dir
            if recordCamera { try startCamera(into: dir) }
            try startMic(into: dir)
            try await startScreen(into: dir)

            startedAt = Date()
            elapsed = 0
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let s = self.startedAt else { return }
                    self.elapsed = Date().timeIntervalSince(s)
                }
            }
            isRecording = true
            status = "מקליט"
            NSApp.windows.first(where: { $0.identifier?.rawValue.contains("main") == true || $0.title == "StudioRec" })?
                .miniaturize(nil)
        } catch {
            status = "שגיאה: \(error.localizedDescription)"
            await cleanup()
        }
    }

    private func makeSessionDir() throws -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let dir = Self.rootDir.appendingPathComponent(f.string(from: Date()))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func startScreen(into dir: URL) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { String($0.displayID) == displayID }) ?? content.displays.first else {
            throw NSError(domain: "StudioRec", code: 1, userInfo: [NSLocalizedDescriptionKey: "לא נמצא מסך"])
        }
        // מסתירים את StudioRec עצמו מההקלטה. הבועה מורכבת בייצוא מקובץ המצלמה.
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
        outCfg.outputURL = dir.appendingPathComponent("screen.mov")
        outCfg.videoCodecType = .hevc
        outCfg.outputFileType = .mov
        let output = SCRecordingOutput(configuration: outCfg, delegate: self)
        try stream.addRecordingOutput(output)
        try await stream.startCapture()
        self.stream = stream
        self.recordingOutput = output
    }

    private func startMic(into dir: URL) throws {
        guard let mic = AVCaptureDevice(uniqueID: micID) ?? AVCaptureDevice.default(for: .audio) else {
            throw NSError(domain: "StudioRec", code: 2, userInfo: [NSLocalizedDescriptionKey: "לא נמצא מיקרופון"])
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: mic)
        let output = AVCaptureAudioFileOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw NSError(domain: "StudioRec", code: 3, userInfo: [NSLocalizedDescriptionKey: "המיקרופון תפוס"])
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
        output.startRecording(to: dir.appendingPathComponent("mic.wav"), outputFileType: .wav, recordingDelegate: self)
        micSession = session
        micOutput = output
    }

    private func startCamera(into dir: URL) throws {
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
        output.startRecording(to: dir.appendingPathComponent("camera.mov"), recordingDelegate: self)
        camSession = session
        camOutput = output
        bubble.show(session: session)
    }

    // MARK: עצירה

    func stop() async {
        guard isRecording else { return }
        status = "שומר"
        timer?.invalidate()
        timer = nil
        await cleanup()
        if let dir = sessionDir {
            writeMetadata(to: dir)
            lastSessionURL = dir
        }
        isRecording = false
        status = "נשמר. ההקלטה מחכה בעורך"
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first(where: { $0.isMiniaturized })?.deminiaturize(nil)
    }

    private func cleanup() async {
        if let s = stream { try? await s.stopCapture() }
        micOutput?.stopRecording()
        camOutput?.stopRecording()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        micSession?.stopRunning()
        camSession?.stopRunning()
        bubble.hide()
        stream = nil; recordingOutput = nil
        micSession = nil; micOutput = nil
        camSession = nil; camOutput = nil
    }

    private func writeMetadata(to dir: URL) {
        let iso = ISO8601DateFormatter()
        var files = ["screen.mov", "mic.wav"]
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("camera.mov").path) { files.append("camera.mov") }
        let meta: [String: Any] = [
            "startedAt": iso.string(from: startedAt ?? Date()),
            "stoppedAt": iso.string(from: Date()),
            "files": files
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
