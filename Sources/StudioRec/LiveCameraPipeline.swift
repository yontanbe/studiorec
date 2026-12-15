import AppKit
import AVFoundation
import Combine
import CoreImage
import SwiftUI
import Vision

@MainActor
final class LiveCameraPipeline: NSObject, ObservableObject {
    /// Only whether there is a picture is published. The frames themselves go straight to the preview layers:
    /// publishing 30 images a second made SwiftUI lay out the whole window for every camera frame, which kept the
    /// main thread busy all the time, and in a long recording the Stop click never got its turn.
    @Published private(set) var hasPreview = false
    private(set) var previewImage: CGImage? {
        didSet {
            if hasPreview != (previewImage != nil) { hasPreview = previewImage != nil }
            for view in previewViews.allObjects { view.show(previewImage) }
        }
    }
    private let previewViews = NSHashTable<CameraFrameView>.weakObjects()

    func attach(_ view: CameraFrameView) {
        guard !previewViews.contains(view) else { return }
        previewViews.add(view)
        view.show(previewImage)
    }

    func detach(_ view: CameraFrameView) { previewViews.remove(view) }

    @Published var isRunning: Bool = false
    @Published var background: BackgroundConfig = BackgroundConfig() {
        didSet {
            let config = background
            worker.queue.async { [worker] in worker.background = config }
        }
    }

    private let worker = CameraCapture()
    private var requestedDevice: String?
    private var previewRequest: Task<Void, Never>?
    private var generation = 0
    private var recording = false
    /// True from startPreview until stopPreview; lets the app restart a preview that died with its device.
    private(set) var previewWanted = false

    override init() {
        super.init()
        worker.onPreview = { [weak self] image, generation in
            guard let self, self.generation == generation else { return }
            self.previewImage = image
        }
        worker.onSessionFailure = { [weak self] generation in
            guard let self, self.generation == generation, !self.recording else { return }
            // The device went away or was taken over: show that instead of a frozen frame, and allow a restart.
            self.isRunning = false
            self.previewImage = nil
            self.requestedDevice = nil
        }
    }

    func startPreview(deviceID: String) {
        previewWanted = true
        guard !recording, requestedDevice != deviceID else { return }
        previewRequest?.cancel()
        requestedDevice = deviceID
        generation += 1
        let generation = generation
        previewImage = nil
        isRunning = false
        previewRequest = Task {
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled, self.generation == generation else { return }
            do {
                guard allowed else { throw captureError(tr("אין הרשאת מצלמה", "Camera access is denied")) }
                try await configure(deviceID: deviceID, generation: generation)
            } catch {
                if self.generation == generation { requestedDevice = nil }
            }
        }
    }

    func stopPreview() {
        guard !recording else { return }
        previewWanted = false
        previewRequest?.cancel()
        previewRequest = nil
        requestedDevice = nil
        generation += 1
        isRunning = false
        previewImage = nil
        worker.queue.async { [worker] in worker.stop() }
    }

    func setCamera(deviceID: String) {
        startPreview(deviceID: deviceID)
    }

    func prepareForRecording(deviceID: String) async throws {
        previewRequest?.cancel()
        previewRequest = nil
        if requestedDevice != deviceID || !isRunning {
            requestedDevice = deviceID
            generation += 1
            previewImage = nil
            isRunning = false
        }
        do {
            try await configure(deviceID: deviceID, generation: generation)
        } catch {
            requestedDevice = nil
            throw error
        }
    }

    private func configure(deviceID: String, generation: Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            worker.queue.async { [worker] in
                continuation.resume(with: Result { try worker.start(deviceID: deviceID, generation: generation) })
            }
        }
        if self.generation == generation { isRunning = true }
    }

    /// Hops to the capture queue without blocking the main thread if that queue is busy opening a device.
    func startRecording(to url: URL, timeline: CaptureTimeline) async throws {
        guard !recording else { throw captureError(tr("המצלמה כבר מקליטה", "The camera is already recording")) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            worker.queue.async { [worker] in
                continuation.resume(with: Result { try worker.startRecording(to: url, timeline: timeline) })
            }
        }
        recording = true
    }

    func finishRecording() async -> Error? {
        guard recording else { return nil }
        let result = await withCheckedContinuation { continuation in
            worker.queue.async { [worker] in
                worker.finishRecording { continuation.resume(returning: $0) }
            }
        }
        recording = false
        return result
    }
}

/// Draws camera frames by swapping the contents of one layer: no SwiftUI update and no layout per frame.
final class CameraFrameView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contentsGravity = .resizeAspectFill
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // Clicks and drags belong to the views around the picture (the bubble is moved by dragging it).
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = image
        CATransaction.commit()
    }
}

struct CameraFrames: NSViewRepresentable {
    let pipeline: LiveCameraPipeline

    final class Coordinator { var pipeline: LiveCameraPipeline? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> CameraFrameView {
        let view = CameraFrameView()
        context.coordinator.pipeline = pipeline
        pipeline.attach(view)
        return view
    }

    func updateNSView(_ view: CameraFrameView, context: Context) {
        guard context.coordinator.pipeline !== pipeline else { return }
        context.coordinator.pipeline?.detach(view)
        context.coordinator.pipeline = pipeline
        pipeline.attach(view)
    }

    static func dismantleNSView(_ view: CameraFrameView, coordinator: Coordinator) {
        coordinator.pipeline?.detach(view)
    }
}

private final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "studiorec.camera.video", qos: .userInitiated)
    var background = BackgroundConfig()
    var onPreview: (@MainActor (CGImage, Int) -> Void)?
    var onSessionFailure: (@MainActor (Int) -> Void)?

    private let compositor = CameraBackgroundCompositor()
    private let previewSlot = DispatchSemaphore(value: 1)
    private var session: AVCaptureSession?
    private var activeOutput: AVCaptureVideoDataOutput?
    private var deviceID: String?
    private var generation = 0
    private var mirrorInSoftware = false
    private var lastPreviewTime: UInt64 = 0
    private var recordingURL: URL?
    private var timeline: CaptureTimeline?
    private var movie: CaptureMovieWriter?
    private var recordingError: Error?
    private var movieSize: (width: Int, height: Int)?

    func start(deviceID: String, generation: Int) throws {
        self.generation = generation
        if self.deviceID == deviceID, session?.isRunning == true { return }
        stop()
        guard let device = captureDevice(id: deviceID, mediaType: .video) else {
            throw captureError(tr("לא נמצאה מצלמה", "No camera found"))
        }

        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        // The preset must be one this device supports, chosen with the input attached: an empty session reports 1080p
        // as settable, and then refuses a 720p camera (the built-in FaceTime camera) with "could not open".
        guard session.canAddInput(input) else {
            throw captureError(tr("לא ניתן לפתוח את המצלמה", "Could not open the camera"))
        }
        session.addInput(input)
        for preset in [AVCaptureSession.Preset.hd1920x1080, .hd1280x720, .high]
        where device.supportsSessionPreset(preset) && session.canSetSessionPreset(preset) {
            session.sessionPreset = preset
            break
        }
        guard session.canAddOutput(output) else {
            throw captureError(tr("לא ניתן להציג את המצלמה", "Could not connect the camera output"))
        }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: queue)

        let mirror = device.position != .back
        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirror
            mirrorInSoftware = false
        } else {
            mirrorInSoftware = mirror
        }
        session.startRunning()
        guard session.isRunning else {
            throw captureError(tr("המצלמה לא הופעלה", "The camera did not start"))
        }
        observeRuntimeErrors(of: session)
        self.session = session
        activeOutput = output
        self.deviceID = deviceID
    }

    private var runtimeObserver: NSObjectProtocol?
    private static let mediaServicesWereReset = -11819   // AVErrorMediaServicesWereReset

    /// A camera that is unplugged or taken over mid-recording stops delivering frames; record why once.
    private func observeRuntimeErrors(of session: AVCaptureSession) {
        if let runtimeObserver { NotificationCenter.default.removeObserver(runtimeObserver) }
        runtimeObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionRuntimeError, object: session, queue: nil
        ) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            guard let self else { return }
            self.queue.async {
                // The capture daemon restarting is recoverable: start the same session again.
                if (error as NSError?)?.code == Self.mediaServicesWereReset, let session = self.session, !session.isRunning {
                    session.startRunning()
                    if session.isRunning { return }
                }
                if self.timeline != nil {
                    if self.recordingError == nil {
                        self.recordingError = error ?? captureError(tr("המצלמה נותקה", "The camera stopped unexpectedly"))
                    }
                } else {
                    let generation = self.generation
                    DispatchQueue.main.async { [onSessionFailure = self.onSessionFailure] in onSessionFailure?(generation) }
                }
            }
        }
    }

    func stop() {
        if let runtimeObserver {
            NotificationCenter.default.removeObserver(runtimeObserver)
            self.runtimeObserver = nil
        }
        activeOutput = nil
        session?.stopRunning()
        session = nil
        deviceID = nil
    }

    func startRecording(to url: URL, timeline: CaptureTimeline) throws {
        guard session?.isRunning == true else {
            throw captureError(tr("המצלמה לא הופעלה", "The camera did not start"))
        }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        self.timeline = timeline
        recordingURL = url
        recordingError = nil
        movieSize = nil
    }

    func finishRecording(completion: @escaping (Error?) -> Void) {
        let writer = movie
        let error = recordingError
        timeline?.close()
        let end = timeline?.endTime
        movie = nil
        timeline = nil
        recordingURL = nil
        recordingError = nil
        movieSize = nil
        guard let writer else {
            completion(error ?? captureError(tr("לא התקבלו תמונות מהמצלמה", "No camera frames were captured")))
            return
        }
        writer.prepareToFinish(at: end)
        Task {
            let writerError = await writer.finish()
            completion(error ?? writerError)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        autoreleasepool {
            guard output === activeOutput, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            let shouldPreview = now - lastPreviewTime >= 20_000_000 && previewSlot.wait(timeout: .now()) == .success
            let pts = hostTime(of: sampleBuffer, from: session?.synchronizationClock)
            let origin = timeline?.origin(for: .camera, at: pts)
            let width = CVPixelBufferGetWidth(pixels)
            let height = CVPixelBufferGetHeight(pixels)
            // The movie is created at the first frame's size; a camera that changes format mid-recording
            // would otherwise write mismatched buffers, so those frames are skipped.
            let sizeMatches = movieSize.map { $0.width == width && $0.height == height } ?? true
            let shouldRecord = origin.map { pts >= $0 } == true && recordingError == nil && sizeMatches
            guard shouldPreview || shouldRecord else { return }

            let orientation: CGImagePropertyOrientation = mirrorInSoftware ? .upMirrored : .up
            let frame = CIImage(cvPixelBuffer: pixels).oriented(orientation)
            let result = compositor.composite(frame, pixels: pixels, orientation: orientation, config: background)
            var previewFrame = result
            if let origin, shouldRecord, let url = recordingURL {
                do {
                    if movie == nil {
                        movie = try CaptureMovieWriter(url: url, width: width, height: height, codec: .h264,
                                                       bitRate: 14_000_000, systemAudio: false)
                        movieSize = (width, height)
                    }
                    let duration = CMSampleBufferGetDuration(sampleBuffer)
                    try movie?.appendVideo(at: pts, origin: origin, duration: duration) { pool in
                        if background.mode == .none, !mirrorInSoftware { return pixels }
                        var destination: CVPixelBuffer?
                        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destination) == kCVReturnSuccess,
                              let destination else { return nil }
                        compositor.context.render(result, to: destination, bounds: frame.extent,
                                                  colorSpace: CameraBackgroundCompositor.colorSpace)
                        if shouldPreview { previewFrame = CIImage(cvPixelBuffer: destination) }
                        return destination
                    }
                } catch {
                    recordingError = error
                }
            }
            if shouldPreview {
                lastPreviewTime = now
                // The on-screen preview is small: render it at ≤540p so the main thread and GPU keep up with 30 fps.
                let scale = min(1, 540 / frame.extent.height)
                let small = previewFrame.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let image = compositor.context.createCGImage(small, from: small.extent.intersection(CGRect(x: 0, y: 0, width: frame.extent.width * scale, height: frame.extent.height * scale)))
                let generation = generation
                DispatchQueue.main.async { [onPreview, previewSlot] in
                    if let image { onPreview?(image, generation) }
                    previewSlot.signal()
                }
            }
        }
    }
}
