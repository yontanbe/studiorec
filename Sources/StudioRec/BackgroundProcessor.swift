import Foundation
import AVFoundation
import Vision
import CoreImage

/// מחליף את הרקע מאחוריך בקובץ המצלמה: טשטוש או תמונה. רץ מקומית עם Vision של אפל.
enum BackgroundProcessor {
    static func process(input: URL, output: URL, mode: String, imageURL: URL?,
                        progress: @escaping (Double) -> Void) throws {
        let asset = AVURLAsset(url: input)
        guard let track = asset.tracks(withMediaType: .video).first else {
            throw NSError(domain: "StudioRec", code: 10, userInfo: [NSLocalizedDescriptionKey: "no camera video"])
        }
        let w = Int(track.naturalSize.width)
        let h = Int(track.naturalSize.height)
        let duration = asset.duration.seconds

        let reader = try AVAssetReader(asset: asset)
        let readOut = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        readOut.alwaysCopiesSampleData = false
        reader.add(readOut)

        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let writeIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 14_000_000]
        ])
        writeIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: writeIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h
        ])
        writer.add(writeIn)

        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? NSError(domain: "StudioRec", code: 11)
        }

        let ctx = CIContext()
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8

        var bgImage: CIImage? = nil
        if mode == "image", let u = imageURL, let img = CIImage(contentsOf: u) {
            bgImage = aspectFill(img, width: w, height: h)
        }

        var started = false
        while let sample = readOut.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if !started {
                writer.startSession(atSourceTime: pts)
                started = true
            }
            let frame = CIImage(cvPixelBuffer: pb)
            var result = frame
            let handler = VNImageRequestHandler(cvPixelBuffer: pb, options: [:])
            try? handler.perform([request])
            if let maskPB = request.results?.first?.pixelBuffer {
                var mask = CIImage(cvPixelBuffer: maskPB)
                mask = mask.transformed(by: CGAffineTransform(scaleX: CGFloat(w) / mask.extent.width,
                                                              y: CGFloat(h) / mask.extent.height))
                let bg = bgImage ?? frame.clampedToExtent().applyingGaussianBlur(sigma: 30).cropped(to: frame.extent)
                result = frame.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: bg,
                    kCIInputMaskImageKey: mask
                ])
            }
            while !writeIn.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
            guard let pool = adaptor.pixelBufferPool else { continue }
            var outPB: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB)
            guard let out = outPB else { continue }
            ctx.render(result, to: out)
            adaptor.append(out, withPresentationTime: pts)
            if duration > 0 { progress(min(1, pts.seconds / duration)) }
        }

        writeIn.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        if writer.status != .completed {
            throw writer.error ?? NSError(domain: "StudioRec", code: 12)
        }
    }

    static func aspectFill(_ img: CIImage, width: Int, height: Int) -> CIImage {
        let ext = img.extent
        let s = max(CGFloat(width) / ext.width, CGFloat(height) / ext.height)
        let scaled = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let dx = scaled.extent.origin.x + (scaled.extent.width - CGFloat(width)) / 2
        let dy = scaled.extent.origin.y + (scaled.extent.height - CGFloat(height)) / 2
        return scaled.transformed(by: CGAffineTransform(translationX: -dx, y: -dy))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }
}
