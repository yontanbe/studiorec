import AVFoundation
import AppKit

/// Filmstrip thumbnails and waveform peaks for the editor timeline (DaVinci-style tracks).
@MainActor
final class TimelineMedia: ObservableObject {
    @Published private(set) var thumbs: [CGImage] = []
    @Published private(set) var peaks: [Float] = []
    private var loadedKey = ""

    func load(_ session: RecSession) async {
        let clean = session.has("mic_clean.wav")
        let key = "\(session.id)|\(clean)|\(session.has("screen.mov"))"
        guard key != loadedKey else { return }
        loadedKey = key
        let audio = session.file(clean ? "mic_clean.wav" : "mic.wav")
        let video = session.file(session.has("screen.mov") ? "screen.mov" : "camera.mov")
        async let p = Task.detached(priority: .utility) { await Self.waveform(audio, buckets: 700) }.value
        async let t = Task.detached(priority: .utility) { await Self.filmstrip(video, count: 16) }.value
        let (newPeaks, newThumbs) = await (p, t)
        peaks = newPeaks
        thumbs = newThumbs
    }

    nonisolated static func waveform(_ url: URL, buckets: Int) async -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let seconds = try? await asset.load(.duration).seconds, seconds > 0,
              let reader = try? AVAssetReader(asset: asset) else { return [] }
        let rate = 8000.0
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: 1, AVSampleRateKey: rate,
        ])
        reader.add(output)
        guard reader.startReading() else { return [] }
        let perBucket = max(1, Int(seconds * rate) / buckets)
        var peaks = [Float](repeating: 0, count: buckets)
        var index = 0
        while let sample = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(sample) {
            let length = CMBlockBufferGetDataLength(block)
            var data = [Int16](repeating: 0, count: length / 2)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &data)
            for value in data {
                let bucket = min(buckets - 1, index / perBucket)
                peaks[bucket] = max(peaks[bucket], abs(Float(value)) / 32768)
                index += 1
            }
        }
        let top = peaks.max() ?? 0
        guard top > 0 else { return peaks }
        return peaks.map { ($0 / top).squareRoot() }
    }

    nonisolated static func filmstrip(_ url: URL, count: Int) async -> [CGImage] {
        let asset = AVURLAsset(url: url)
        guard let seconds = try? await asset.load(.duration).seconds, seconds > 0 else { return [] }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 180)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let times = (0..<count).map { CMTime(seconds: seconds * (Double($0) + 0.5) / Double(count), preferredTimescale: 600) }
        var images: [CGImage] = []
        for await result in generator.images(for: times) {
            if case .success(_, let image, _) = result { images.append(image) }
        }
        return images
    }
}
