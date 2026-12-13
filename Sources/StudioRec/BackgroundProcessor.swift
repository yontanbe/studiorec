import AVFoundation
import CoreImage
import Metal
import Vision

/// Shared by live capture and the offline camera export.
final class CameraBackgroundCompositor {
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    let context: CIContext = {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false]
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }()

    enum Quality { case live, offline }

    let quality: Quality
    private let segmentation: VNGeneratePersonSegmentationRequest
    private var cachedPath: String?
    private var cachedImage: CIImage?

    // Temporal mask smoothing state (raw mask space, 8-bit).
    private var smoothed: [UInt8] = []
    private var smoothedSize = (w: 0, h: 0)
    private var lastMask: CIImage?
    private var frameIndex = 0
    /// Exponential moving average of composite() wall time, seconds. Drives the live performance guard.
    private(set) var averageSeconds: Double = 0
    /// Live path only: when frames cost more than the budget, drop to a cheaper pipeline.
    private(set) var lowCost = false
    static let liveBudgetSeconds = 0.026
    /// Test hook: when set, used instead of Vision's person mask (raw mask space).
    var maskOverride: CIImage?

    init(quality: Quality = .live) {
        self.quality = quality
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = quality == .offline ? .accurate : .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        segmentation = request
    }

    // MARK: Pure helpers (unit-tested)

    /// Blur radius for the background, proportional to frame height so 720p...4K look identical.
    /// `strength` 0.15...1.0 maps to ~0.9%...7.5% of the frame height (10...81 px at 1080p); at the top end
    /// the room is unrecognisable.
    static func blurSigma(strength: Double, frameHeight: Double) -> Double {
        let s = strength.isFinite ? min(1, max(0.15, strength)) : 0.85
        let h = frameHeight.isFinite && frameHeight > 0 ? frameHeight : 1080
        let t = (s - 0.15) / 0.85
        return h * (0.0093 + t * (0.075 - 0.0093))
    }

    struct EdgeParams: Equatable { var erodeDivisor: Double; var featherScale: Double; var gain: Double; var center: Double }
    /// Tight: threshold above 0.5 so semi-confident areas (chair backs, shelves, held objects) drop to background.
    static func edgeParams(_ edge: BackgroundEdge) -> EdgeParams {
        switch edge {
        case .tight: return EdgeParams(erodeDivisor: 540, featherScale: 0.8, gain: 3.4, center: 0.68)
        case .normal: return EdgeParams(erodeDivisor: 720, featherScale: 1, gain: 2.0, center: 0.55)
        case .soft: return EdgeParams(erodeDivisor: 1080, featherScale: 1.5, gain: 1.4, center: 0.45)
        }
    }

    /// Feather (gaussian sigma, in frame pixels) applied to the upscaled person mask.
    static func featherSigma(frameHeight: Double, maskHeight: Double) -> Double {
        guard frameHeight > 0, maskHeight > 0 else { return 1 }
        let upscale = frameHeight / maskHeight
        return max(frameHeight * 0.0028, upscale * 0.42)
    }

    /// Blends `current` into `previous` in place: out = prev * keep + cur * (1 - keep).
    static func smooth(previous: inout [UInt8], current: [UInt8], keep: Int) {
        guard previous.count == current.count else { previous = current; return }
        let k = max(0, min(256, keep))
        for i in 0..<current.count {
            previous[i] = UInt8((Int(previous[i]) * k + Int(current[i]) * (256 - k)) >> 8)
        }
    }

    // MARK: Compositing

    func composite(_ frame: CIImage, pixels: CVPixelBuffer,
                   orientation: CGImagePropertyOrientation = .up,
                   maskTransform: CGAffineTransform? = nil,
                   config: BackgroundConfig) -> CIImage {
        guard config.mode != .none else { return frame }
        let started = CACurrentMediaTime()
        defer {
            let dt = CACurrentMediaTime() - started
            averageSeconds = averageSeconds == 0 ? dt : averageSeconds * 0.9 + dt * 0.1
            if quality == .live {
                if averageSeconds > Self.liveBudgetSeconds * 1.15 { lowCost = true }
                else if averageSeconds < Self.liveBudgetSeconds * 0.6 { lowCost = false }
            }
        }
        frameIndex += 1
        let bounds = frame.extent
        guard bounds.width > 0, bounds.height > 0, bounds.width.isFinite, bounds.height.isFinite else { return frame }

        // In low-cost mode run the (expensive) segmentation every other frame and reuse the last mask.
        var rawMask: CIImage?
        if let maskOverride {
            rawMask = maskOverride
        } else if lowCost, frameIndex % 2 == 0, let lastMask {
            rawMask = lastMask
        } else {
            let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: orientation, options: [:])
            guard (try? handler.perform([segmentation])) != nil,
                  let observation = segmentation.results?.first else { return frame }
            rawMask = smoothedMask(from: observation.pixelBuffer) ?? CIImage(cvPixelBuffer: observation.pixelBuffer)
            lastMask = rawMask
        }
        guard var mask = rawMask, mask.extent.width > 0, mask.extent.height > 0, mask.extent.width.isFinite else { return frame }

        let maskPixels = mask.extent
        let maskSize = maskTransform == nil ? bounds.size :
            CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        mask = mask.transformed(by: CGAffineTransform(scaleX: maskSize.width / maskPixels.width,
                                                      y: maskSize.height / maskPixels.height))
        if let maskTransform { mask = mask.transformed(by: maskTransform) }
        mask = refine(mask, bounds: bounds, edge: config.edge, maskHeight: Double(maskPixels.height) * Double(bounds.height) / Double(maskSize.height))

        return frame.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: backdrop(for: frame, config: config),
            kCIInputMaskImageKey: mask
        ]).cropped(to: bounds)
    }

    /// Erode the halo, feather the edge, then re-sharpen with a gentle contrast curve so the transition is
    /// a few soft pixels instead of a hard outline or a wide glow.
    private func refine(_ mask: CIImage, bounds: CGRect, edge: BackgroundEdge, maskHeight: Double) -> CIImage {
        let p = Self.edgeParams(edge)
        let h = Double(bounds.height)
        var out = mask.clampedToExtent()
        if !lowCost {
            let radius = max(1, (h / p.erodeDivisor).rounded())
            out = out.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: radius])
        }
        let feather = Self.featherSigma(frameHeight: h, maskHeight: maskHeight) * p.featherScale
        out = out.applyingGaussianBlur(sigma: feather)
        let k = p.gain, bias = 0.5 - k * p.center
        out = out.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0)
        ]).applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ])
        return out.cropped(to: bounds)
    }

    /// Temporal smoothing in raw mask space; returns nil if the buffer cannot be read.
    private func smoothedMask(from buffer: CVPixelBuffer) -> CIImage? {
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w > 0, h > 0, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var current = [UInt8](repeating: 0, count: w * h)
        current.withUnsafeMutableBufferPointer { dst in
            for y in 0..<h {
                memcpy(dst.baseAddress! + y * w, base + y * stride, w)
            }
        }
        if smoothedSize.w != w || smoothedSize.h != h || smoothed.isEmpty {
            smoothed = current
            smoothedSize = (w, h)
        } else {
            // 0.35 of the previous frame: removes edge shimmer while following motion with ~1 frame lag.
            Self.smooth(previous: &smoothed, current: current, keep: 90)
        }
        let data = Data(smoothed)
        return CIImage(bitmapData: data, bytesPerRow: w, size: CGSize(width: w, height: h),
                       format: .L8, colorSpace: nil)
    }

    private func backdrop(for frame: CIImage, config: BackgroundConfig) -> CIImage {
        let bounds = frame.extent
        switch config.mode {
        case .none:
            return frame
        case .blur:
            let sigma = Self.blurSigma(strength: config.blurStrength, frameHeight: Double(bounds.height))
            // Blurring a downscaled copy is far cheaper and just as smooth at these radii.
            let down: CGFloat = sigma >= 28 ? 0.25 : (sigma >= 12 ? 0.5 : 1)
            // (>=28px sigma blurs a 4x-downscaled copy)
            if down == 1 {
                return frame.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: bounds)
            }
            let small = frame.clampedToExtent().transformed(by: CGAffineTransform(scaleX: down, y: down))
                .applyingGaussianBlur(sigma: sigma * Double(down))
            return small.transformed(by: CGAffineTransform(scaleX: 1 / down, y: 1 / down))
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.06])
                .cropped(to: bounds)
        case .studioDark:
            return studioBackdrop(in: bounds, light: color(0x364657), dark: color(0x090c12))
        case .studioWarm:
            return studioBackdrop(in: bounds, light: color(0x8d542b), dark: color(0x201a1d))
        case .gradient:
            return gradient(in: bounds, preset: config.gradientPreset)
        case .image:
            if config.imagePath != cachedPath {
                cachedPath = config.imagePath
                cachedImage = cachedPath.flatMap {
                    CIImage(contentsOf: URL(fileURLWithPath: $0), options: [.applyOrientationProperty: true])
                }
            }
            if let cachedImage {
                return Self.aspectFill(cachedImage, in: bounds)
            }
            return frame
        }
    }

    private func studioBackdrop(in bounds: CGRect, light: CIColor, dark: CIColor) -> CIImage {
        let radius = max(bounds.width, bounds.height)
        guard let base = CIFilter(name: "CIRadialGradient", parameters: [
            kCIInputCenterKey: CIVector(x: bounds.midX, y: bounds.minY + bounds.height * 0.66),
            "inputRadius0": radius * 0.05,
            "inputRadius1": radius * 0.76,
            "inputColor0": light,
            "inputColor1": dark
        ])?.outputImage else { return CIImage(color: dark).cropped(to: bounds) }
        return base
            .cropped(to: bounds)
            .applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.38, kCIInputRadiusKey: 1.3])
            .cropped(to: bounds)
    }

    private func gradient(in bounds: CGRect, preset: String) -> CIImage {
        let colors: (UInt32, UInt32)
        switch preset {
        case "midnight": colors = (0x121b3b, 0x513b80)
        case "sunset": colors = (0x421b4f, 0xbf6342)
        case "emerald": colors = (0x0b292a, 0x27846a)
        case "purple": colors = (0x301c59, 0x81439e)
        default: colors = (0x102747, 0x2b8298)
        }
        guard let image = CIFilter(name: "CISmoothLinearGradient", parameters: [
            "inputPoint0": CIVector(x: bounds.minX, y: bounds.minY),
            "inputPoint1": CIVector(x: bounds.maxX, y: bounds.maxY),
            "inputColor0": color(colors.0),
            "inputColor1": color(colors.1)
        ])?.outputImage else { return CIImage(color: color(colors.0)).cropped(to: bounds) }
        return image.cropped(to: bounds)
    }

    private func color(_ rgb: UInt32) -> CIColor {
        CIColor(red: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255)
    }

    static func aspectFill(_ image: CIImage, in bounds: CGRect) -> CIImage {
        let scale = max(bounds.width / image.extent.width, bounds.height / image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return scaled.transformed(by: CGAffineTransform(translationX: bounds.midX - scaled.extent.midX,
                                                       y: bounds.midY - scaled.extent.midY))
            .cropped(to: bounds)
    }
}

enum BackgroundProcessor {
    static func process(input: URL, output: URL, mode: String, imageURL: URL?,
                        progress: @escaping (Double) -> Void) throws {
        let config = BackgroundConfig(mode: BackgroundMode(rawValue: mode) ?? .none, imagePath: imageURL?.path)
        try process(input: input, output: output, config: config, progress: progress)
    }

    static func process(input: URL, output: URL, config: BackgroundConfig,
                        progress: @escaping (Double) -> Void) throws {
        let temporary = output.deletingLastPathComponent().appendingPathComponent(".background-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: temporary) }

        let done = DispatchSemaphore(value: 0)
        let result = BackgroundExportResult()
        let worker = Task.detached {
            do {
                try await export(input: input, output: temporary, config: config, progress: progress)
            } catch {
                result.error = error
            }
            done.signal()
        }
        // Cancelling the caller must stop the export too; otherwise it keeps encoding and then replaces the output.
        while done.wait(timeout: .now() + .milliseconds(200)) == .timedOut {
            if Task.isCancelled { worker.cancel() }
        }
        if Task.isCancelled { throw CancellationError() }
        if let error = result.error { throw error }

        let files = FileManager.default
        if files.fileExists(atPath: output.path) {
            _ = try files.replaceItemAt(output, withItemAt: temporary)
        } else {
            try files.moveItem(at: temporary, to: output)
        }
        progress(1)
    }

    private static func export(input: URL, output: URL, config: BackgroundConfig,
                               progress: @escaping (Double) -> Void) async throws {
        let asset = AVURLAsset(url: input)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw captureError(tr("אין וידאו מהמצלמה", "No camera video found"))
        }
        let (size, preferredTransform) = try await track.load(.naturalSize, .preferredTransform)
        let timeRange = try await track.load(.timeRange)
        let duration = timeRange.duration.seconds
        let oriented = CGRect(origin: .zero, size: size).applying(preferredTransform).integral
        let transform = preferredTransform.concatenating(
            CGAffineTransform(translationX: -oriented.minX, y: -oriented.minY)
        )
        // H.264 needs positive, even dimensions.
        let width = Int(oriented.width) & ~1
        let height = Int(oriented.height) & ~1
        guard width >= 2, height >= 2 else { throw captureError("The camera track has no visible area") }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)

        let reader = try AVAssetReader(asset: asset)
        let source = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        source.alwaysCopiesSampleData = false
        guard reader.canAdd(source) else { throw captureError("Cannot read the camera track") }
        reader.add(source)

        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings(
            codec: .h264, width: width, height: height, bitRate: 14_000_000
        ))
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: video, sourcePixelBufferAttributes: videoPixelAttributes(width: width, height: height)
        )
        guard writer.canAdd(video) else { throw captureError("Cannot encode the camera track") }
        writer.add(video)
        guard reader.startReading(), writer.startWriting() else {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            throw reader.error ?? writer.error ?? captureError("Could not start the background export")
        }

        do {
            try await copyFrames(source: source, reader: reader, writer: writer, adaptor: adaptor,
                                 transform: transform, bounds: bounds, duration: duration,
                                 config: config, progress: progress)
            await writer.finishWriting()
            guard writer.status == .completed else {
                throw writer.error ?? captureError("Could not finish the background export")
            }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
    }

    private static func copyFrames(source: AVAssetReaderTrackOutput, reader: AVAssetReader,
                                   writer: AVAssetWriter, adaptor: AVAssetWriterInputPixelBufferAdaptor,
                                   transform: CGAffineTransform, bounds: CGRect, duration: Double,
                                   config: BackgroundConfig, progress: @escaping (Double) -> Void) async throws {
        guard let first = source.copyNextSampleBuffer() else {
            throw reader.error ?? captureError("The camera track contains no frames")
        }
        let start = CMSampleBufferGetPresentationTimeStamp(first)
        writer.startSession(atSourceTime: start)
        guard let pool = adaptor.pixelBufferPool else { throw captureError("Cannot allocate camera buffers") }

        let compositor = CameraBackgroundCompositor(quality: .offline)
        let video = adaptor.assetWriterInput
        var next: CMSampleBuffer? = first
        var lastPercent = -1
        while let sample = next {
            try Task.checkCancellation()
            while !video.isReadyForMoreMediaData {
                guard writer.status == .writing else {
                    throw writer.error ?? captureError("The background export writer stopped")
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let appended = autoreleasepool {
                guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return false }
                var destination: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destination) == kCVReturnSuccess,
                      let destination else { return false }
                let frame = CIImage(cvPixelBuffer: pixels).transformed(by: transform)
                let result = compositor.composite(frame, pixels: pixels, maskTransform: transform, config: config)
                compositor.context.render(result, to: destination, bounds: bounds,
                                          colorSpace: CameraBackgroundCompositor.colorSpace)
                return adaptor.append(destination, withPresentationTime: pts)
            }
            guard appended else { throw writer.error ?? captureError("Could not write a camera frame") }
            if duration > 0 {
                // One callback per percent: the receiver hops to the main actor for each.
                let fraction = min(1, max(0, (pts - start).seconds / duration))
                let percent = fraction.isFinite ? Int(fraction * 100) : 0
                if percent != lastPercent {
                    lastPercent = percent
                    progress(fraction)
                }
            }
            next = source.copyNextSampleBuffer()
        }
        if let error = reader.error { throw error }
        if duration.isFinite, duration > 0 {
            writer.endSession(atSourceTime: start + CMTime(seconds: duration, preferredTimescale: 60_000))
        }
        video.markAsFinished()
    }

    static func aspectFill(_ image: CIImage, width: Int, height: Int) -> CIImage {
        CameraBackgroundCompositor.aspectFill(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
}

private final class BackgroundExportResult: @unchecked Sendable {
    var error: Error?
}
