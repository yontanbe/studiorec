import AppKit
import AVFoundation
import Combine
import ScreenCaptureKit

@MainActor
final class Recorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var isPaused = false
    @Published var status = ""
    @Published var recordCamera = true
    @Published var recordScreen = true
    @Published var recordSystemAudio = true
    @Published var countdown: Int? = nil
    @Published var elapsed: TimeInterval = 0
    @Published var lastSessionURL: URL?
    @Published var flash: String? = nil
    @Published var displays: [DeviceOption] = []
    @Published var windows: [DeviceOption] = []
    @Published var cameras: [DeviceOption] = []
    @Published var mics: [DeviceOption] = []
    @Published var displayID = ""
    @Published var selectedWindowID = ""
    @Published var cameraID = "" {
        didSet {
            if cameraID != oldValue, cameraPipeline.isRunning, !transitioning && !isRecording {
                cameraPipeline.setCamera(deviceID: cameraID)
            }
        }
    }
    @Published var micID = ""
    @Published var selectedPreset: TemplatePreset = TemplatePreset.builtIn[0]
    @Published var activeLayout = "loom"
    @Published var liveBackground = BackgroundConfig()
    @Published var isCapturingMicAudio = false
    @Published var script: String = UserDefaults.standard.string(forKey: "prompterScript") ?? "" {
        didSet { UserDefaults.standard.set(script, forKey: "prompterScript") }
    }
    @Published var showPrompter = true
    @Published var prompterRunning = false
    @Published var prompterSpeed = 1.2
    @Published var prompterOffset: CGFloat = 0
    @Published var prompterFontSize: CGFloat = 26
    @Published private(set) var transitioning = false

    let cameraPipeline = LiveCameraPipeline()
    weak var mic: MicMonitor?

    private let bubble = CameraBubble()
    private let hud = RecordingHUDPanel()
    private let micQueue = DispatchQueue(label: "studiorec.mic.recording", qos: .userInitiated)
    private var screen: ScreenCaptureSegment?
    private var microphone: MicrophoneCapture?
    private var timeline: CaptureTimeline?
    private var cameraRecording = false
    private var sources: RecordingSources?
    private var sessionDir: URL?
    private var startedAt: Date?
    private var initialPreset = TemplatePreset.builtIn[0]
    private var accumulated: TimeInterval = 0
    private var segIndex = 0
    private var markers: [Marker] = []
    private var sceneChanges: [SceneEvent] = []
    private var captureIssues: [String] = []
    private var timer: Timer?
    private var flashTask: Task<Void, Never>?
    private var stopRequested = false
    private var lastMicBuffer: UInt64?

    static var rootDir: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioRec", isDirectory: true)
    }

    override init() {
        super.init()
        status = tr("מוכן להקלטה", "Ready to record")
    }

    func refreshDevices() async {
        let cameras = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices
        self.cameras = cameras.map { DeviceOption(id: $0.uniqueID, name: $0.localizedName) }
        if !self.cameras.contains(where: { $0.id == cameraID }) {
            cameraID = AVCaptureDevice.default(for: .video)?.uniqueID ?? self.cameras.first?.id ?? ""
        }

        let microphones = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
        ).devices
        mics = microphones.map { DeviceOption(id: $0.uniqueID, name: $0.localizedName) }
        if !mics.contains(where: { $0.id == micID }) {
            micID = AVCaptureDevice.default(for: .audio)?.uniqueID ?? mics.first?.id ?? ""
        }

        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        else { return }
        displays = content.displays.enumerated().map { index, display in
            DeviceOption(id: String(display.displayID),
                         name: "\(tr("מסך", "Display")) \(index + 1)  \(display.width)×\(display.height)")
        }
        windows = content.windows.filter(Self.isCaptureWindow).map { window in
            let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let app = window.owningApplication?.applicationName ?? ""
            return DeviceOption(id: String(window.windowID), name: app.isEmpty ? title : "\(app) — \(title)")
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if !displays.contains(where: { $0.id == displayID }) { displayID = displays.first?.id ?? "" }
        if !windows.contains(where: { $0.id == selectedWindowID }) { selectedWindowID = "" }
    }

    func requestPermissions() async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        if recordCamera { _ = await AVCaptureDevice.requestAccess(for: .video) }
        if recordScreen, !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    }

    func startPreviewIfNeeded() {
        guard recordCamera else {
            stopPreviewIfIdle()
            return
        }
        cameraPipeline.startPreview(deviceID: cameraID)
    }

    func stopPreviewIfIdle() {
        if !isRecording && !transitioning { cameraPipeline.stopPreview() }
    }

    func applyPreset(_ preset: TemplatePreset) {
        selectedPreset = preset
        if isRecording {
            switchLiveLayout(preset.layout)
        } else {
            activeLayout = preset.layout
            bubble.update(shape: preset.camShape)
        }
    }

    func switchLiveLayout(_ layout: String) {
        let changed = activeLayout != layout
        activeLayout = layout
        if changed, isRecording {
            sceneChanges.append(SceneEvent(time: currentElapsed, layout: layout))
        }
        updateBubble()
        let preset = TemplatePreset.builtIn.first { $0.layout == layout }
        showFlash(preset?.displayName ?? layout)
    }

    func updateLiveBackground(_ config: BackgroundConfig) {
        liveBackground = config
        cameraPipeline.background = config
    }

    func start() async {
        guard !isRecording, !transitioning else { return }
        transitioning = true
        defer {
            countdown = nil
            transitioning = false
        }

        await requestPermissions()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            status = tr("אין הרשאת מיקרופון", "Microphone access is denied")
            return
        }
        if recordCamera, AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
            status = tr("אין הרשאת מצלמה", "Camera access is denied")
            return
        }
        if recordScreen, !CGPreflightScreenCaptureAccess() {
            status = tr("אין הרשאת הקלטת מסך", "Screen recording access is denied")
            return
        }

        do {
            for number in (1...3).reversed() {
                countdown = number
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            countdown = nil
            status = tr("פותח מקורות הקלטה", "Starting capture")
            let directory = try makeSessionDir()
            sessionDir = directory
            sources = RecordingSources(cameraID: recordCamera ? cameraID : nil, micID: micID,
                                       displayID: recordScreen && selectedWindowID.isEmpty ? displayID : nil,
                                       windowID: recordScreen && !selectedWindowID.isEmpty ? selectedWindowID : nil,
                                       systemAudio: recordScreen && recordSystemAudio)
            initialPreset = selectedPreset
            segIndex = 0
            elapsed = 0
            accumulated = 0
            markers = []
            sceneChanges = activeLayout == initialPreset.layout ? [] : [SceneEvent(time: 0, layout: activeLayout)]
            captureIssues = []
            prompterOffset = 0
            if let sources { await mic?.suspendForRecording(deviceID: sources.micID) }
            cameraPipeline.background = liveBackground
            try await startSegment()
            startedAt = Date()
            isRecording = true
            isPaused = false
            prompterRunning = !script.isEmpty
            status = tr("מקליט", "Recording")
            let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            updateBubble()
            hud.show(recorder: self, mic: mic)
            mainWindow()?.miniaturize(nil)
        } catch {
            if let directory = sessionDir { try? FileManager.default.removeItem(at: directory) }
            sessionDir = nil
            sources = nil
            mic?.resumeAfterRecording(deviceID: micID)
            status = error is CancellationError
                ? tr("מוכן להקלטה", "Ready to record")
                : tr("שגיאה: ", "Error: ") + error.localizedDescription
        }
    }

    func pause() async {
        guard isRecording, !isPaused, !transitioning else { return }
        transitioning = true
        isPaused = true
        prompterRunning = false
        status = tr("מושהה", "Paused")
        let errors = await closeSegment()
        noteCaptureIssues(errors)
        transitioning = false
        if stopRequested { await stop() }
    }

    func resume() async {
        guard isRecording, isPaused, !transitioning else { return }
        transitioning = true
        do {
            try await startSegment()
            isPaused = false
            prompterRunning = !script.isEmpty
            status = tr("מקליט", "Recording")
        } catch {
            showFlash(tr("לא ניתן להמשיך: ", "Could not resume: ") + error.localizedDescription)
        }
        transitioning = false
        if stopRequested { await stop() }
    }

    func togglePause() async {
        if isPaused { await resume() } else { await pause() }
    }

    func stop() async {
        guard isRecording else { return }
        if transitioning {
            stopRequested = true
            return
        }
        transitioning = true
        stopRequested = false
        status = tr("שומר", "Saving")
        timer?.invalidate()
        timer = nil
        prompterRunning = false
        if !isPaused {
            let errors = await closeSegment()
            noteCaptureIssues(errors)
        }
        hud.hide()
        bubble.hide()

        var saved: URL?
        if let directory = sessionDir {
            do {
                try writeMetadata(to: directory)
                try finalizeFiles(in: directory)
                saved = directory
            } catch {
                captureIssues.append(error.localizedDescription)
            }
        }
        sessionDir = nil
        sources = nil
        isRecording = false
        isPaused = false
        stopRequested = false
        transitioning = false
        stopPreviewIfIdle()
        mic?.resumeAfterRecording(deviceID: micID)
        if let issue = captureIssues.first {
            status = tr("שגיאת הקלטה: ", "Recording error: ") + issue
        } else {
            status = tr("נשמר. ההקלטה מחכה בעורך", "Saved. Your recording is in the editor")
        }
        NSApp.activate(ignoringOtherApps: true)
        mainWindow()?.deminiaturize(nil)
        if let saved { lastSessionURL = saved }
    }

    func addMarker(_ type: String) {
        guard isRecording else { return }
        markers.append(Marker(type: type, time: currentElapsed))
        showFlash(type == "cut_prev" ? tr("סומן: המשפט האחרון יימחק", "Marked: last sentence will be cut")
                                     : tr("סימנייה נוספה", "Bookmark added"))
    }

    func showFlash(_ text: String) {
        flashTask?.cancel()
        flash = text
        flashTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { self?.flash = nil }
        }
    }

    private var currentElapsed: TimeInterval {
        accumulated + (timeline?.duration ?? 0)
    }

    private func tick() {
        elapsed = currentElapsed
        if let lastMicBuffer, DispatchTime.now().uptimeNanoseconds - lastMicBuffer > 600_000_000 {
            isCapturingMicAudio = false
            self.lastMicBuffer = nil
            mic?.resetLevel()
        }
        if prompterRunning && showPrompter { prompterOffset += CGFloat(prompterSpeed) * 4 }
    }

    private func updateBubble() {
        guard isRecording, sources?.cameraID != nil, activeLayout != "screen" else {
            bubble.hide()
            return
        }
        let preset = selectedPreset.layout == activeLayout ? selectedPreset :
            TemplatePreset.builtIn.first { $0.layout == activeLayout } ?? selectedPreset
        bubble.mic = mic
        bubble.show(pipeline: cameraPipeline, shape: preset.camShape)
    }

    private func mainWindow() -> NSWindow? {
        NSApp.windows.first { $0.title == "StudioRec" || $0.identifier?.rawValue.contains("main") == true }
    }

    private func makeSessionDir() throws -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let base = formatter.string(from: Date())
        let files = FileManager.default
        try files.createDirectory(at: Self.rootDir, withIntermediateDirectories: true)
        var directory = Self.rootDir.appendingPathComponent(base, isDirectory: true)
        var suffix = 2
        while files.fileExists(atPath: directory.path) {
            directory = Self.rootDir.appendingPathComponent("\(base)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func startSegment() async throws {
        guard let directory = sessionDir, let sources else { return }
        let index = segIndex + 1
        let number = String(format: "%03d", index)
        let screenURL = directory.appendingPathComponent("screen_\(number).mov")
        let cameraURL = directory.appendingPathComponent("camera_\(number).mov")
        let micURL = directory.appendingPathComponent("mic_\(number).wav")
        let primary: CaptureTimeline.Source = sources.capturesScreen ? .screen :
            (sources.cameraID != nil ? .camera : .mic)
        let timeline = CaptureTimeline(primary: primary)
        self.timeline = timeline

        do {
            if let cameraID = sources.cameraID {
                try await cameraPipeline.prepareForRecording(deviceID: cameraID)
            }
            let filter = sources.capturesScreen ? try await screenFilter(for: sources) : nil
            microphone = try await startMicrophone(deviceID: sources.micID, url: micURL, timeline: timeline)
            if sources.cameraID != nil {
                try cameraPipeline.startRecording(to: cameraURL, timeline: timeline)
                cameraRecording = true
            }
            if let filter {
                let screen = try ScreenCaptureSegment(filter: filter, url: screenURL, systemAudio: sources.systemAudio,
                                                      timeline: timeline) { [weak self] error in
                    self?.showFlash(tr("לכידת המסך הופסקה: ", "Screen capture stopped: ") + error.localizedDescription)
                }
                self.screen = screen
                try await screen.start()
            }
            segIndex = index
        } catch {
            _ = await closeSegment(countDuration: false)
            for url in [screenURL, cameraURL, micURL] { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    private func startMicrophone(deviceID: String, url: URL,
                                 timeline: CaptureTimeline) async throws -> MicrophoneCapture {
        try await withCheckedThrowingContinuation { continuation in
            micQueue.async { [weak self, micQueue] in
                continuation.resume(with: Result {
                    let capture = try MicrophoneCapture(deviceID: deviceID, queue: micQueue, url: url, timeline: timeline) {
                        [weak self] db in
                        guard let self, self.timeline === timeline, timeline.endTime == nil else { return }
                        self.lastMicBuffer = DispatchTime.now().uptimeNanoseconds
                        if !self.isCapturingMicAudio { self.isCapturingMicAudio = true }
                        self.mic?.pushExternalLevel(db: db)
                    }
                    try capture.start()
                    return capture
                })
            }
        }
    }

    private func closeSegment(countDuration: Bool = true) async -> [Error?] {
        timeline?.close()
        if countDuration { accumulated = currentElapsed }
        self.timeline = nil
        elapsed = accumulated
        isCapturingMicAudio = false
        lastMicBuffer = nil
        mic?.resetLevel()

        let screen = screen
        let microphone = microphone
        let cameraRecording = cameraRecording
        self.screen = nil
        self.microphone = nil
        self.cameraRecording = false
        async let screenError = screen?.finish()
        async let cameraError = cameraRecording ? cameraPipeline.finishRecording() : nil
        async let micError = finishMicrophone(microphone)
        return await [screenError, cameraError, micError]
    }

    private func finishMicrophone(_ microphone: MicrophoneCapture?) async -> Error? {
        guard let microphone else { return nil }
        return await withCheckedContinuation { continuation in
            micQueue.async { continuation.resume(returning: microphone.finishRecording()) }
        }
    }

    private func noteCaptureIssues(_ errors: [Error?]) {
        let issues = errors.compactMap { $0?.localizedDescription }
        captureIssues.append(contentsOf: issues)
        if let issue = issues.first { showFlash(issue) }
    }

    private static func isCaptureWindow(_ window: SCWindow) -> Bool {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return window.isOnScreen && window.windowLayer == 0 && window.owningApplication?.processID != ownPID
            && window.frame.width >= 120 && window.frame.height >= 80
            && window.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func screenFilter(for sources: RecordingSources) async throws -> SCContentFilter {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        if let id = sources.windowID {
            guard let window = content.windows.first(where: { String($0.windowID) == id && Self.isCaptureWindow($0) }) else {
                throw captureError(tr("חלון ההקלטה אינו זמין", "The selected window is unavailable"))
            }
            return SCContentFilter(desktopIndependentWindow: window)
        }
        guard let display = content.displays.first(where: { String($0.displayID) == sources.displayID })
                ?? (sources.displayID == "" ? content.displays.first : nil) else {
            throw captureError(tr("מסך ההקלטה אינו זמין", "The selected display is unavailable"))
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == ownPID }
        return SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
    }

    private func finalizeFiles(in directory: URL) throws {
        guard segIndex == 1 else { return }
        let files = FileManager.default
        for (kind, ext) in [("screen", "mov"), ("camera", "mov"), ("mic", "wav")] {
            let source = directory.appendingPathComponent("\(kind)_001.\(ext)")
            if files.fileExists(atPath: source.path) {
                try files.moveItem(at: source, to: directory.appendingPathComponent("\(kind).\(ext)"))
            }
        }
    }

    private func writeMetadata(to directory: URL) throws {
        let iso = ISO8601DateFormatter()
        let metadata = SessionMeta(
            startedAt: startedAt.map { iso.string(from: $0) }, stoppedAt: iso.string(from: Date()),
            segments: segIndex, duration: accumulated, markers: markers, sceneChanges: sceneChanges,
            backgroundAppliedLive: liveBackground.mode != .none, initialLayout: initialPreset.layout,
            initialTheme: initialPreset.stageTheme, initialCamShape: initialPreset.camShape
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(metadata).write(to: directory.appendingPathComponent("session.json"), options: .atomic)
    }
}

private struct RecordingSources {
    let cameraID: String?
    let micID: String
    let displayID: String?
    let windowID: String?
    let systemAudio: Bool

    var capturesScreen: Bool { displayID != nil || windowID != nil }
}

func captureDevice(id: String, mediaType: AVMediaType) -> AVCaptureDevice? {
    id.isEmpty ? AVCaptureDevice.default(for: mediaType) : AVCaptureDevice(uniqueID: id)
}

func captureError(_ message: String) -> NSError {
    NSError(domain: "StudioRec.Capture", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

func hostTime(of sample: CMSampleBuffer, from clock: CMClock?) -> CMTime {
    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
    guard pts.isNumeric, let clock else { return pts }
    return CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock())
}

/// Starts all tracks on the primary source's first sample and stops them on one host-clock boundary.
final class CaptureTimeline: @unchecked Sendable {
    enum Source { case screen, camera, mic }

    private let primary: Source
    private let lock = NSLock()
    private var first: CMTime?
    private var end: CMTime?

    init(primary: Source) { self.primary = primary }

    func origin(for source: Source, at pts: CMTime) -> CMTime? {
        lock.lock()
        defer { lock.unlock() }
        guard pts.isNumeric, end.map({ pts < $0 }) ?? true else { return nil }
        if first == nil, end == nil, source == primary { first = pts }
        return first
    }

    var endTime: CMTime? {
        lock.lock()
        defer { lock.unlock() }
        return end
    }

    var duration: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        guard let first else { return nil }
        return max(0, ((end ?? CMClockGetTime(CMClockGetHostTimeClock())) - first).seconds)
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if end == nil { end = CMClockGetTime(CMClockGetHostTimeClock()) }
    }
}

func videoSettings(codec: AVVideoCodecType, width: Int, height: Int, bitRate: Int) -> [String: Any] {
    [
        AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: bitRate, AVVideoAllowFrameReorderingKey: false
        ]
    ]
}

func videoPixelAttributes(width: Int, height: Int) -> [String: Any] {
    [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        kCVPixelBufferMetalCompatibilityKey as String: true
    ]
}

/// Mutated on a source's serial queue until preparation for finalization is complete.
final class CaptureMovieWriter {
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pool: CVPixelBufferPool
    private let audio: AVAssetWriterInput?
    private var start: CMTime?
    private var lastVideoPTS: CMTime?
    private var lastAudioPTS: CMTime?
    private var lastFrame: CVPixelBuffer?
    private var videoFormat: CMVideoFormatDescription?
    private var finishError: Error?

    init(url: URL, width: Int, height: Int, codec: AVVideoCodecType, bitRate: Int, systemAudio: Bool) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings(
            codec: codec, width: width, height: height, bitRate: bitRate
        ))
        video.expectsMediaDataInRealTime = true
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, videoPixelAttributes(width: width, height: height) as CFDictionary,
                                      &pool) == kCVReturnSuccess, let pool else {
            throw captureError("Cannot allocate recording buffers")
        }
        self.pool = pool
        guard writer.canAdd(video) else { throw captureError("Cannot add the video encoder") }
        writer.add(video)

        if systemAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw captureError("Cannot add the system audio encoder") }
            writer.add(input)
            audio = input
        } else {
            audio = nil
        }

        guard writer.startWriting() else { throw writer.error ?? captureError("Cannot start writing the movie") }
    }

    deinit {
        if writer.status == .writing { writer.cancelWriting() }
    }

    func appendVideo(at pts: CMTime, origin: CMTime, duration: CMTime = CMTime(value: 1, timescale: 30),
                     makeFrame: (CVPixelBufferPool) -> CVPixelBuffer?) throws {
        guard pts >= origin, lastVideoPTS.map({ pts > $0 }) ?? true else { return }
        guard writer.status == .writing else { throw writer.error ?? captureError("Movie writer stopped") }
        guard video.isReadyForMoreMediaData else { return }
        if start == nil {
            writer.startSession(atSourceTime: origin)
            start = origin
        }
        guard let frame = makeFrame(pool) else { return }
        let matchesFormat = videoFormat.map { CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: frame) } ?? false
        if !matchesFormat {
            let result = CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: frame,
                                                                    formatDescriptionOut: &videoFormat)
            guard result == noErr else { throw captureError("Cannot describe a video frame") }
        }
        guard let videoFormat else { throw captureError("No video frame format") }
        let sampleDuration = duration.isNumeric && duration > .zero ? duration : CMTime(value: 1, timescale: 30)
        // The first camera frame can arrive a fraction of a frame after the screen clock starts.
        let presentationTime = lastVideoPTS == nil ? origin : pts
        var timing = CMSampleTimingInfo(duration: sampleDuration, presentationTimeStamp: presentationTime,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: frame, formatDescription: videoFormat, sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr, let sample, video.append(sample) else {
            throw writer.error ?? captureError("Cannot write a video frame")
        }
        lastVideoPTS = presentationTime
        lastFrame = frame
    }

    func appendAudio(_ sample: CMSampleBuffer) throws {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard let start, let audio, pts.isNumeric, pts >= start,
              lastAudioPTS.map({ pts > $0 }) ?? true else { return }
        guard writer.status == .writing else { throw writer.error ?? captureError("Movie writer stopped") }
        guard audio.isReadyForMoreMediaData else { return }
        guard audio.append(sample) else { throw writer.error ?? captureError("Cannot write system audio") }
        lastAudioPTS = pts
    }

    func repeatFrame(at pts: CMTime) throws {
        guard let lastVideoPTS, let lastFrame, let start, pts - lastVideoPTS >= CMTime(value: 1, timescale: 30) else { return }
        try appendVideo(at: pts, origin: start) { _ in lastFrame }
    }

    func prepareToFinish(at end: CMTime?) {
        if writer.status != .writing {
            finishError = writer.error ?? captureError("Movie writer stopped")
        } else if lastVideoPTS == nil {
            writer.cancelWriting()
            finishError = captureError(tr("לא התקבלו תמונות וידאו", "No video frames were captured"))
        } else {
            do {
                if let end, let start, end > start {
                    try repeatFrame(at: end - CMTime(value: 1, timescale: 30))
                    if audio != nil, lastAudioPTS == nil {
                        try appendAudio(Self.silentAudio(at: start, before: end))
                    }
                    writer.endSession(atSourceTime: end)
                }
                video.markAsFinished()
                audio?.markAsFinished()
            } catch {
                finishError = error
                writer.cancelWriting()
            }
        }
        lastFrame = nil
    }

    // A quiet system-audio segment still needs an AAC track for the segment concatenator.
    private static func silentAudio(at start: CMTime, before end: CMTime) throws -> CMSampleBuffer {
        let frames = max(1, Int(min(1024, (end - start).seconds * 48_000)))
        let bytes = frames * 2 * MemoryLayout<Float>.stride
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                   channels: 2, interleaved: true)!
        var block: CMBlockBuffer?
        var sample: CMSampleBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ) == noErr, let block,
              CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) == noErr,
              CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format.formatDescription,
                sampleCount: frames, presentationTimeStamp: start, packetDescriptions: nil, sampleBufferOut: &sample
              ) == noErr, let sample else {
            throw captureError("Could not create the silent system audio track")
        }
        return sample
    }

    func finish() async -> Error? {
        if let finishError {
            try? FileManager.default.removeItem(at: writer.outputURL)
            return finishError
        }
        await writer.finishWriting()
        if writer.status == .completed { return nil }
        try? FileManager.default.removeItem(at: writer.outputURL)
        return writer.error ?? captureError("Could not finish writing the movie")
    }
}

private final class ScreenCaptureSegment: NSObject, SCStreamOutput, SCStreamDelegate {
    private let queue = DispatchQueue(label: "studiorec.screen.capture", qos: .userInitiated)
    private let timeline: CaptureTimeline
    private let movie: CaptureMovieWriter
    private let reportError: @MainActor (Error) -> Void
    private var stream: SCStream?
    private var writeError: Error?
    private var lastRepeatTime: CMTime?
    private var started = false
    private var finished = false

    init(filter: SCContentFilter, url: URL, systemAudio: Bool, timeline: CaptureTimeline,
         reportError: @escaping @MainActor (Error) -> Void) throws {
        self.timeline = timeline
        self.reportError = reportError
        let info = SCShareableContent.info(for: filter)
        let pixelWidth = info.contentRect.width * CGFloat(info.pointPixelScale)
        let pixelHeight = info.contentRect.height * CGFloat(info.pointPixelScale)
        guard pixelWidth >= 2, pixelHeight >= 2 else { throw captureError("The capture target has no visible area") }
        let scale = min(1, 7680 / pixelWidth, 4320 / pixelHeight)
        let width = max(2, Int(pixelWidth * scale) & ~1)
        let height = max(2, Int(pixelHeight * scale) & ~1)
        let bitRate = min(45_000_000, max(12_000_000, width * height * 5))
        movie = try CaptureMovieWriter(url: url, width: width, height: height, codec: .hevc,
                                       bitRate: bitRate, systemAudio: systemAudio)
        super.init()

        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 5
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.capturesAudio = systemAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if systemAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        self.stream = stream
    }

    func start() async throws {
        try await stream?.startCapture()
        started = true
    }

    func finish() async -> Error? {
        var stopError: Error?
        if started, let stream {
            do { try await stream.stopCapture() } catch { stopError = error }
        }
        stream = nil
        let failure = await withCheckedContinuation { continuation in
            queue.async { [self] in
                finished = true
                movie.prepareToFinish(at: timeline.endTime)
                continuation.resume(returning: writeError)
            }
        }
        let writerError = await movie.finish()
        return failure ?? writerError ?? stopError
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard !finished, writeError == nil, sampleBuffer.isValid else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isNumeric, timeline.endTime.map({ pts < $0 }) ?? true else { return }
        do {
            switch type {
            case .screen:
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]]
                let rawStatus = attachments?.first?[.status] as? Int
                let status = rawStatus.flatMap(SCFrameStatus.init(rawValue:))
                if status == .idle {
                    if lastRepeatTime.map({ (pts - $0).seconds >= 1 }) ?? true {
                        try movie.repeatFrame(at: pts)
                        lastRepeatTime = pts
                    }
                    return
                }
                guard status == .complete || status == .started || status == nil,
                      let frame = CMSampleBufferGetImageBuffer(sampleBuffer),
                      let origin = timeline.origin(for: .screen, at: pts) else { return }
                try movie.appendVideo(at: pts, origin: origin) { _ in frame }
                lastRepeatTime = pts
            case .audio:
                if CMSampleBufferDataIsReady(sampleBuffer) { try movie.appendAudio(sampleBuffer) }
            @unknown default:
                break
            }
        } catch {
            writeError = error
            DispatchQueue.main.async { [reportError] in reportError(error) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [self] in
            guard !finished, writeError == nil else { return }
            writeError = error
            DispatchQueue.main.async { [reportError] in reportError(error) }
        }
    }
}
