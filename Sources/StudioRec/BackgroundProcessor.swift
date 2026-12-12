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

    private let segmentation: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }()
    private var cachedPath: String?
    private var cachedImage: CIImage?

    func composite(_ frame: CIImage, pixels: CVPixelBuffer,
                   orientation: CGImagePropertyOrientation = .up,
                   maskTransform: CGAffineTransform? = nil,
                   config: BackgroundConfig) -> CIImage {
        guard config.mode != .none else { return frame }
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: orientation, options: [:])
        guard (try? handler.perform([segmentation])) != nil,
              let observation = segmentation.results?.first else { return frame }

        let bounds = frame.extent
        var mask = CIImage(cvPixelBuffer: observation.pixelBuffer)
        let maskSize = maskTransform == nil ? bounds.size :
            CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        mask = mask.transformed(by: CGAffineTransform(scaleX: maskSize.width / mask.extent.width,
                                                      y: maskSize.height / mask.extent.height))
        if let maskTransform { mask = mask.transformed(by: maskTransform) }
        return frame.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: backdrop(for: frame, config: config),
            kCIInputMaskImageKey: mask
        ]).cropped(to: bounds)
    }

    private func backdrop(for frame: CIImage, config: BackgroundConfig) -> CIImage {
        let bounds = frame.extent
        switch config.mode {
        case .none:
            return frame
        case .blur:
            let strength = min(1, max(0.15, config.blurStrength))
            let sigma = 10 + 35 * (strength - 0.15) / 0.85
            return frame.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: bounds)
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
        return CIFilter(name: "CIRadialGradient", parameters: [
            kCIInputCenterKey: CIVector(x: bounds.midX, y: bounds.minY + bounds.height * 0.66),
            "inputRadius0": radius * 0.05,
            "inputRadius1": radius * 0.76,
            "inputColor0": light,
            "inputColor1": dark
        ])!.outputImage!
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
        return CIFilter(name: "CISmoothLinearGradient", parameters: [
            "inputPoint0": CIVector(x: bounds.minX, y: bounds.minY),
            "inputPoint1": CIVector(x: bounds.maxX, y: bounds.maxY),
            "inputColor0": color(colors.0),
            "inputColor1": color(colors.1)
        ])!.outputImage!.cropped(to: bounds)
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
        Task.detached {
            do {
                try await export(input: input, output: temporary, config: config, progress: progress)
            } catch {
                result.error = error
            }
            done.signal()
        }
        done.wait()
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
        let width = Int(oriented.width)
        let height = Int(oriented.height)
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

        let compositor = CameraBackgroundCompositor()
        let video = adaptor.assetWriterInput
        var next: CMSampleBuffer? = first
        while let sample = next {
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
            if duration > 0 { progress(min(1, max(0, (pts - start).seconds / duration))) }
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
