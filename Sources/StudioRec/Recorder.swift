import Foundation
import AVFoundation
import ScreenCaptureKit

/// מקליט שלושה ערוצים נפרדים לתיקיית הקלטה אחת: מסך, מצלמה, מיקרופון.
@MainActor
final class Recorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var status = "מוכן"
    @Published var recordCamera = true
    @Published var recordSystemAudio = false
    @Published var lastSessionURL: URL?

    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var camSession: AVCaptureSession?
    private var camOutput: AVCaptureMovieFileOutput?
    private var micSession: AVCaptureSession?
    private var micOutput: AVCaptureAudioFileOutput?
    private var sessionDir: URL?
    private var startedAt: Date?

    // MARK: הרשאות

    func requestPermissions() async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        _ = await AVCaptureDevice.requestAccess(for: .video)
        CGRequestScreenCaptureAccess()
    }

    // MARK: התחלה

    func start() async {
        guard !isRecording else { return }
        do {
            let dir = try makeSessionDir()
            sessionDir = dir
            startedAt = Date()

            try await startScreen(into: dir)
            try startMic(into: dir)
            if recordCamera { try startCamera(into: dir) }

            isRecording = true
            status = "מקליט"
        } catch {
            status = "שגיאה: \(error.localizedDescription)"
        }
    }

    private func makeSessionDir() throws -> URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let dir = movies.appendingPathComponent("StudioRec/\(f.string(from: Date()))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func startScreen(into dir: URL) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "StudioRec", code: 1, userInfo: [NSLocalizedDescriptionKey: "לא נמצא מסך"])
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = display.width * 2
        cfg.height = display.height * 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.showsCursor = true
        cfg.capturesAudio = recordSystemAudio

        let stream = SCStream(filter: filter, configuration: cfg, delegate: nil)

        let outCfg = SCRecordingOutputConfiguration()
        outCfg.outputURL = dir.appendingPathComponent("screen.mov")
        outCfg.videoCodecType = .hevc
        outCfg.outputFileType = .mov
        let output = SCRecordingOutput(configuration: outCfg, delegate: nil)
        try stream.addRecordingOutput(output)
        try await stream.startCapture()

        self.stream = stream
        self.recordingOutput = output
    }

    private func startMic(into dir: URL) throws {
        guard let mic = AVCaptureDevice.default(for: .audio) else {
            throw NSError(domain: "StudioRec", code: 2, userInfo: [NSLocalizedDescriptionKey: "לא נמצא מיקרופון"])
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: mic)
        let output = AVCaptureAudioFileOutput()
        session.addInput(input)
        session.addOutput(output)
        session.startRunning()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        output.startRecording(to: dir.appendingPathComponent("mic.wav"), outputFileType: .wav, recordingDelegate: self)
        micSession = session
        micOutput = output
    }

    private func startCamera(into dir: URL) throws {
        guard let cam = AVCaptureDevice.default(for: .video) else { return }
        let session = AVCaptureSession()
        session.sessionPreset = .high
        let input = try AVCaptureDeviceInput(device: cam)
        let output = AVCaptureMovieFileOutput()
        session.addInput(input)
        session.addOutput(output)
        session.startRunning()
        output.startRecording(to: dir.appendingPathComponent("camera.mov"), recordingDelegate: self)
        camSession = session
        camOutput = output
    }

    // MARK: עצירה

    func stop() async {
        guard isRecording else { return }
        status = "שומר"
        do { try await stream?.stopCapture() } catch {}
        micOutput?.stopRecording()
        camOutput?.stopRecording()
        try? await Task.sleep(nanoseconds: 800_000_000)
        micSession?.stopRunning()
        camSession?.stopRunning()

        if let dir = sessionDir {
            writeMetadata(to: dir)
            lastSessionURL = dir
        }
        stream = nil; recordingOutput = nil
        micSession = nil; micOutput = nil
        camSession = nil; camOutput = nil
        isRecording = false
        status = "נשמר"
    }

    private func writeMetadata(to dir: URL) {
        let meta: [String: Any] = [
            "startedAt": ISO8601DateFormatter().string(from: startedAt ?? Date()),
            "stoppedAt": ISO8601DateFormatter().string(from: Date()),
            "files": ["screen.mov", "mic.wav"] + (recordCamera ? ["camera.mov"] : [])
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
