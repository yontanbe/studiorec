import AVFoundation
import Combine

@MainActor
final class MicMonitor: NSObject, ObservableObject {
    @Published var level: Float = 0
    @Published var peakDB: Float = -60
    @Published var deviceName: String = ""
    @Published var running: Bool = false

    var isHearingVoice: Bool { level > 0.06 }

    private let queue = DispatchQueue(label: "studiorec.mic.monitor", qos: .userInitiated)
    private var deviceID: String?
    private var generation = 0
    private var ownedByRecorder = false

    private var idleSuspended = false
    private var idleDeviceID: String?

    /// App went to the background with nothing recording: release the microphone until it comes back.
    func suspendForIdle() {
        guard !idleSuspended else { return }
        idleSuspended = true
        let id = ownedByRecorder ? nil : deviceID
        if !ownedByRecorder { stop() }
        idleDeviceID = id
    }

    func resumeFromIdle() {
        guard idleSuspended else { return }
        idleSuspended = false
        if let id = idleDeviceID {
            idleDeviceID = nil
            start(deviceID: id)
        }
    }

    func start(deviceID: String) {
        guard !ownedByRecorder else { return }
        if idleSuspended {
            idleDeviceID = deviceID
            return
        }
        guard self.deviceID != deviceID else { return }
        stop()
        self.deviceID = deviceID
        let generation = generation
        queue.async { [weak self, queue, state] in
            do {
                let capture = try MicrophoneCapture(deviceID: deviceID, queue: queue) { [weak self] db in
                    guard let self, self.generation == generation else { return }
                    self.pushExternalLevel(db: db)
                }
                try capture.start()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.running = true
                    self.deviceName = capture.deviceName
                }
                // Queue ownership lets a subsequent stop drain even while the main queue is busy.
                state.capture = capture
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.deviceID = nil
                }
            }
        }
    }

    func stop() {
        generation += 1
        deviceID = nil
        idleDeviceID = nil
        running = false
        resetLevel()
        queue.async { [state] in
            state.capture?.stop()
            state.capture = nil
        }
    }

    func resetLevel() {
        if ownedByRecorder { running = false }
        level = 0
        peakDB = -60
    }

    func pushExternalLevel(db: Float) {
        if ownedByRecorder, !running { running = true }
        let db = db.isFinite ? db : -60
        let normalized = max(0, min(1, (db + 55) / 55))
        let smoothed = level * 0.55 + normalized * 0.45
        // Every change re-renders every view that observes the meter (the whole record screen), 30 times a second.
        // Sub-pixel changes in the bar and sub-decibel jitter in the readout are not worth a render.
        if abs(smoothed - level) >= 0.012 || smoothed == 0 && level != 0 { level = smoothed }
        if abs(db - peakDB) >= 1 { peakDB = db }
    }

    func suspendForRecording(deviceID: String) async {
        ownedByRecorder = true
        stop()
        deviceName = captureDevice(id: deviceID, mediaType: .audio)?.localizedName ?? ""
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    func resumeAfterRecording(deviceID: String) {
        ownedByRecorder = false
        start(deviceID: deviceID)
    }

    private let state = MonitorCaptureState()
}

private final class MonitorCaptureState: @unchecked Sendable {
    var capture: MicrophoneCapture?
}

final class MicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static let sampleRate = 48_000.0
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let meter: @MainActor (Float) -> Void
    private let levelSlot = DispatchSemaphore(value: 1)
    private let timeline: CaptureTimeline?
    private let recordingURL: URL?
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private var file: WaveWriter?
    private var audioBuffer: AVAudioPCMBuffer?
    private var writtenFrames: Int64 = 0
    private var hasRecordedAudio = false
    private var failure: Error?
    private var lastMeterTime: UInt64 = 0
    private var runtimeObserver: NSObjectProtocol?
    private static let mediaServicesWereReset = -11819   // AVErrorMediaServicesWereReset
    private let queue: DispatchQueue
    private let requestedDevice: String
    private var stallTimer: DispatchSourceTimer?
    private var lastBufferTime: UInt64 = 0
    private var lastRestart: UInt64 = 0
    private var stalled = false
    /// True when the sound stops arriving, false when it is back. Called on the main thread.
    var onStall: (@MainActor (Bool) -> Void)?
    /// The file can no longer be written. Called on the main thread.
    var onFailure: (@MainActor (Error) -> Void)?
    let deviceName: String

    init(deviceID: String, queue: DispatchQueue, url: URL? = nil, timeline: CaptureTimeline? = nil,
         meter: @escaping @MainActor (Float) -> Void) throws {
#if SOAK
        deviceName = "Test microphone"
        self.queue = queue
        requestedDevice = ""
        self.timeline = timeline
        recordingURL = url
        self.meter = meter
        super.init()
        if let url { file = try WaveWriter(url: url, sampleRate: Int(Self.sampleRate)) }
#else
        guard let device = captureDevice(id: deviceID, mediaType: .audio) else {
            throw captureError(tr("לא נמצא מיקרופון", "No microphone found"))
        }
        deviceName = device.localizedName
        self.queue = queue
        requestedDevice = device.uniqueID
        self.timeline = timeline
        recordingURL = url
        self.meter = meter
        super.init()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw captureError(tr("לא ניתן לפתוח את המיקרופון", "Could not open the microphone"))
        }
        session.addInput(input)
        guard session.canAddOutput(output) else {
            throw captureError(tr("לא ניתן לחבר את המיקרופון", "Could not connect the microphone output"))
        }
        session.addOutput(output)
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        if url != nil {
            // A device that disappears mid-recording is reopened by `checkStall`; the gap is written as silence.
            runtimeObserver = NotificationCenter.default.addObserver(
                forName: .AVCaptureSessionRuntimeError, object: session, queue: nil
            ) { [weak self] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
                guard let self else { return }
                self.queue.async {
                    // The capture daemon restarting is recoverable: keep recording on the same session.
                    if (error as NSError?)?.code == Self.mediaServicesWereReset, !self.session.isRunning {
                        self.session.startRunning()
                        if self.session.isRunning { return }
                    }
                    SafetyLog.write("microphone error: \(error?.localizedDescription ?? "unknown")")
                    self.lastBufferTime = 0
                }
            }
        }
        if let url {
            file = try WaveWriter(url: url, sampleRate: Int(Self.sampleRate))
        }
#endif
    }

    deinit {
        if let runtimeObserver { NotificationCenter.default.removeObserver(runtimeObserver) }
    }

    func start() throws {
#if SOAK
        startFake()
#else
        session.startRunning()
        guard session.isRunning else {
            throw captureError(tr("המיקרופון לא הופעל", "The microphone did not start"))
        }
#endif
        guard recordingURL != nil else { return }
        lastBufferTime = DispatchTime.now().uptimeNanoseconds
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.checkStall() }
        timer.resume()
        stallTimer = timer
    }

    /// Runs every second while recording. A microphone that went quiet (unplugged, USB hiccup) is opened again, for as
    /// long as it takes, into the same file.
    private func checkStall() {
        let now = DispatchTime.now().uptimeNanoseconds
        guard failure == nil, now - min(now, lastBufferTime) > 3_000_000_000 else { return }
        if !stalled {
            stalled = true
            SafetyLog.write("microphone stopped delivering sound")
            DispatchQueue.main.async { [onStall] in onStall?(true) }
        }
        guard now - lastRestart > 6_000_000_000 else { return }
        lastRestart = now
        session.stopRunning()
        guard let device = AVCaptureDevice(uniqueID: requestedDevice),
              let input = try? AVCaptureDeviceInput(device: device) else { return }
        session.beginConfiguration()
        for old in session.inputs { session.removeInput(old) }
        if session.canAddInput(input) { session.addInput(input) }
        session.commitConfiguration()
        session.startRunning()
    }

#if SOAK
    private var fakeTimer: DispatchSourceTimer?

    /// A 220 Hz tone, 1024 samples at a time, on the real clock.
    private func startFake() {
        let start = CMClockGetTime(CMClockGetHostTimeClock())
        var sent: Int64 = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.01)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let due = Int64((CMClockGetTime(CMClockGetHostTimeClock()) - start).seconds * Self.sampleRate)
            while sent + 1024 <= due {
                let buffer = AVAudioPCMBuffer(pcmFormat: self.format, frameCapacity: 1024)!
                buffer.frameLength = 1024
                for i in 0..<1024 { buffer.floatChannelData![0][i] = 0.3 * sinf(Float((sent + Int64(i)) % 2400) * 2 * .pi * 220 / 48_000) }
                let pts = start + CMTime(value: sent, timescale: 48_000)
                sent += 1024
                self.process(buffer, pts: pts)
            }
        }
        timer.resume()
        fakeTimer = timer
    }
#endif

    func stop() {
#if SOAK
        fakeTimer?.cancel()
#endif
        stallTimer?.cancel()
        stallTimer = nil
        session.stopRunning()
    }

    func finishRecording() -> Error? {
        stop()
        if hasRecordedAudio, let file, let timeline, let duration = timeline.duration {
            do {
                try appendSilence(upTo: Int64((duration * Self.sampleRate).rounded()), to: file)
            } catch {
                failure = failure ?? error
            }
        }
        file = nil
        if !hasRecordedAudio, let recordingURL {
            try? FileManager.default.removeItem(at: recordingURL)
            return failure ?? captureError(tr("לא התקבל שמע מהמיקרופון", "No microphone audio was captured"))
        }
        return failure
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let count = CMSampleBufferGetNumSamples(sampleBuffer)
        guard count > 0 else { return }
        if audioBuffer == nil || Int(audioBuffer!.frameCapacity) < count {
            audioBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))
        }
        guard let audioBuffer else { return }
        audioBuffer.frameLength = AVAudioFrameCount(count)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(count),
                                                          into: audioBuffer.mutableAudioBufferList) == noErr else { return }
        process(audioBuffer, pts: hostTime(of: sampleBuffer, from: session.synchronizationClock))
    }

    private func process(_ audioBuffer: AVAudioPCMBuffer, pts: CMTime) {
        guard let samples = audioBuffer.floatChannelData?[0] else { return }
#if SOAK
        if SoakFaults.microphoneIsDown { return }
#endif
        lastBufferTime = DispatchTime.now().uptimeNanoseconds
        if stalled {
            stalled = false
            SafetyLog.write("microphone is back")
            DispatchQueue.main.async { [onStall] in onStall?(false) }
        }

        if let file, let timeline, failure == nil {
            guard let origin = timeline.origin(for: .mic, at: pts) else { return }
            do {
                let start = Int64(((pts - origin).seconds * Self.sampleRate).rounded())
                guard try append(audioBuffer, at: start, limit: timeline.duration, to: file) else { return }
            } catch {
                failure = error
                DispatchQueue.main.async { [onFailure] in onFailure?(error) }
                return
            }
        } else if recordingURL != nil {
            return
        }

        var squares: Float = 0
        for index in 0..<Int(audioBuffer.frameLength) { squares += samples[index] * samples[index] }
        let meanSquare = squares / Float(audioBuffer.frameLength)
        publishLevel(max(-60, 10 * log10(max(1e-6, meanSquare))))
    }

    private func append(_ buffer: AVAudioPCMBuffer, at timestamp: Int64, limit: TimeInterval?,
                        to file: WaveWriter) throws -> Bool {
        // Ignore sub-millisecond timestamp jitter while keeping actual capture gaps in sync.
        let start = writtenFrames > 0 && abs(timestamp - writtenFrames) < 48 ? writtenFrames : timestamp
        let offset = max(0, writtenFrames - start)
        let end = limit.map { Int64(($0 * Self.sampleRate).rounded()) } ?? .max
        let frames = min(Int64(buffer.frameLength) - offset, end - max(start, writtenFrames))
        guard frames > 0 else { return false }

        try appendSilence(upTo: start, to: file)
        if offset > 0, let data = buffer.floatChannelData?[0] {
            memmove(data, data.advanced(by: Int(offset)), Int(frames) * MemoryLayout<Float>.stride)
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard let samples = buffer.floatChannelData?[0] else { return false }
        try file.write(samples, count: Int(frames))
        writtenFrames += frames
        hasRecordedAudio = true
        return true
    }

    private func appendSilence(upTo frame: Int64, to file: WaveWriter) throws {
        guard frame > writtenFrames,
              let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
              let data = silence.floatChannelData?[0] else { return }
        memset(data, 0, Int(silence.frameCapacity) * MemoryLayout<Float>.stride)
        while writtenFrames < frame {
            silence.frameLength = AVAudioFrameCount(min(frame - writtenFrames, Int64(silence.frameCapacity)))
            try file.write(data, count: Int(silence.frameLength))
            writtenFrames += Int64(silence.frameLength)
        }
    }

    private func publishLevel(_ db: Float) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now - lastMeterTime >= 100_000_000, !MainThreadWatch.shared.isOverloaded, levelSlot.wait(timeout: .now()) == .success else { return }
        lastMeterTime = now
        DispatchQueue.main.async { [meter, levelSlot] in
            meter(db)
            levelSlot.signal()
        }
    }
}
