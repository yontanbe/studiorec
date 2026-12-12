import AVFoundation
import Combine
import CoreImage
import Vision

@MainActor
final class LiveCameraPipeline: NSObject, ObservableObject {
    @Published var previewImage: CGImage? = nil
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

    override init() {
        super.init()
        worker.onPreview = { [weak self] image, generation in
            guard let self, self.generation == generation else { return }
            self.previewImage = image
        }
    }

    func startPreview(deviceID: String) {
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

    func startRecording(to url: URL) throws {
        try startRecording(to: url, timeline: CaptureTimeline(primary: .camera))
    }

    func stopRecording() async {
        _ = await finishRecording()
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

    func startRecording(to url: URL, timeline: CaptureTimeline) throws {
        guard !recording else { throw captureError(tr("המצלמה כבר מקליטה", "The camera is already recording")) }
        try worker.queue.sync { try worker.startRecording(to: url, timeline: timeline) }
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

private final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "studiorec.camera.video", qos: .userInitiated)
    var background = BackgroundConfig()
    var onPreview: (@MainActor (CGImage, Int) -> Void)?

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

    func start(deviceID: String, generation: Int) throws {
        self.generation = generation
        if self.deviceID == deviceID, session?.isRunning == true { return }
        stop()
        guard let device = captureDevice(id: deviceID, mediaType: .video) else {
            throw captureError(tr("לא נמצאה מצלמה", "No camera found"))
        }

        let session = AVCaptureSession()
        session.sessionPreset = session.canSetSessionPreset(.hd1920x1080) ? .hd1920x1080 : .high
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        guard session.canAddInput(input) else {
            throw captureError(tr("לא ניתן לפתוח את המצלמה", "Could not open the camera"))
        }
        session.addInput(input)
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
        self.session = session
        activeOutput = output
        self.deviceID = deviceID
    }

    func stop() {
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
            let shouldPreview = now - lastPreviewTime >= 33_000_000 && previewSlot.wait(timeout: .now()) == .success
            let pts = hostTime(of: sampleBuffer, from: session?.synchronizationClock)
            let origin = timeline?.origin(for: .camera, at: pts)
            let shouldRecord = origin.map { pts >= $0 } == true && recordingError == nil
            guard shouldPreview || shouldRecord else { return }

            let orientation: CGImagePropertyOrientation = mirrorInSoftware ? .upMirrored : .up
            let frame = CIImage(cvPixelBuffer: pixels).oriented(orientation)
            let result = compositor.composite(frame, pixels: pixels, orientation: orientation, config: background)
            var previewFrame = result
            if let origin, shouldRecord, let url = recordingURL {
                do {
                    if movie == nil {
                        movie = try CaptureMovieWriter(url: url, width: CVPixelBufferGetWidth(pixels),
                                                       height: CVPixelBufferGetHeight(pixels), codec: .h264,
                                                       bitRate: 14_000_000, systemAudio: false)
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
                let image = compositor.context.createCGImage(previewFrame, from: frame.extent)
                let generation = generation
                DispatchQueue.main.async { [onPreview, previewSlot] in
                    if let image { onPreview?(image, generation) }
                    previewSlot.signal()
                }
            }
        }
    }
}
