#if SOAK
import AppKit
import AVFoundation
import SwiftUI

// Long-recording test, compiled only with `-Xswiftc -DSOAK` (see scripts/soak_test.sh), never into the app people use.
// The whole recorder, window, floating panel and file writers are the real ones; only the devices are replaced by
// generated picture and sound, so it needs no permissions and films nobody.

enum SoakFaults {
    static let began = DispatchTime.now().uptimeNanoseconds
    static func setting(_ name: String) -> String? { ProcessInfo.processInfo.environment[name] }
    /// "20-35" means: seconds 20 to 35 of the recording.
    private static func active(_ name: String) -> Bool {
        guard let start = recordingStart, let value = setting(name) else { return false }
        let range = value.split(separator: "-").compactMap { Double($0) }
        let now = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        return range.count == 2 && now >= range[0] && now < range[1]
    }
    nonisolated(unsafe) static var recordingStart: UInt64?
    static var cameraIsDown: Bool { active("SOAK_CAMERA_DOWN") }
    static var microphoneIsDown: Bool { active("SOAK_MIC_DOWN") }
    nonisolated(unsafe) static var screenFailureUsed = false
    static var screenFailsNow: Bool {
        guard !screenFailureUsed, let start = recordingStart, let at = setting("SOAK_SCREEN_FAIL").flatMap(Double.init),
              Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 >= at else { return false }
        screenFailureUsed = true
        return true
    }
    /// Re-creates the old behaviour (every frame re-renders the window) to prove the test notices it.
    static let oldBehaviour = setting("SOAK_OLD") == "1"
}

/// Moving picture with a block that jumps once a second, so frames differ like a real camera's.
final class SoakPicture {
    private let pool: CVPixelBufferPool
    let width: Int, height: Int
    private var frame = 0

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, videoPixelAttributes(width: width, height: height) as CFDictionary, &pool)
        self.pool = pool!
    }

    func next() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        frame += 1
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height { memset(base + y * stride, Int32((y / 8 + frame) & 0x7f) + 40, width * 4) }
        for y in (height / 3)..<(height / 2) { memset(base + y * stride + ((frame * 7) % (width - 200)) * 4, 230, 800) }
        return buffer
    }
}

final class SoakScreenSegment: ScreenSegment, @unchecked Sendable {
    private let queue = DispatchQueue(label: "soak.screen", qos: .userInitiated)
    private let timeline: CaptureTimeline
    private let movie: CaptureMovieWriter
    private let picture = SoakPicture(width: 2560, height: 1440)
    private let reportError: @MainActor (Error) -> Void
    private var timer: DispatchSourceTimer?
    private var failure: Error?

    init(url: URL, timeline: CaptureTimeline, reportError: @escaping @MainActor (Error) -> Void) throws {
        self.timeline = timeline
        self.reportError = reportError
        movie = try CaptureMovieWriter(url: url, width: 2560, height: 1440, codec: .hevc, bitRate: 18_000_000, systemAudio: false)
    }

    func start() async throws {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / 30)
        timer.setEventHandler { [self] in
            guard failure == nil else { return }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            do {
                if SoakFaults.screenFailsNow { throw captureError("simulated screen failure") }
                guard let origin = timeline.origin(for: .screen, at: now) else { return }
                try movie.appendVideo(at: now, origin: origin) { [picture] _ in picture.next() }
            } catch {
                failure = error
                DispatchQueue.main.async { [reportError] in reportError(error) }
            }
        }
        timer.resume()
        self.timer = timer
    }

    func abandon() {}

    func finish() async -> Error? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                timer?.cancel()
                movie.prepareToFinish(at: timeline.endTime)
                continuation.resume()
            }
        }
        let writerError = await movie.finish()
        return failure ?? writerError
    }
}

@MainActor
enum SoakRunner {
    private static var started = false

    static func start(recorder: Recorder) {
        guard !started, let length = SoakFaults.setting("SOAK_SECONDS").flatMap(Double.init) else { return }
        started = true
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            // macOS reopens a window minimized if the last run ended that way; a person records from an open window.
            for window in NSApp.windows where window.isMiniaturized { window.deminiaturize(nil) }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            SafetyLog.write("soak: start")
            await recorder.start()
            guard recorder.isRecording else { SafetyLog.write("soak: FAILED to start: \(recorder.status)"); exit(2) }
            SoakFaults.recordingStart = DispatchTime.now().uptimeNanoseconds
            // Fully drawn but out of the way of whoever is using the Mac.
            for window in NSApp.windows where window is NSPanel { window.alphaValue = 0.02; window.ignoresMouseEvents = true }
            recorder.addMarker("mark")
            if let freeze = SoakFaults.setting("SOAK_FREEZE_AT").flatMap(Double.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + freeze) {
                    SafetyLog.write("soak: freezing the main thread for good")
                    SafetyLog.flush()
                    while true { usleep(1000) }
                }
            }
            if let busy = SoakFaults.setting("SOAK_BUSY_AT").flatMap(Double.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + busy) { Thread.sleep(forTimeInterval: 3) }
            }
            try? await Task.sleep(nanoseconds: UInt64(length * 1e9))
            await clickStop(recorder)
        }
    }

    /// The longest time the main thread did not answer, in seconds.
    nonisolated private static func longestFreeze(seconds: Double) -> Double {
        let end = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1e9)
        var longest: UInt64 = 0
        while DispatchTime.now().uptimeNanoseconds < end {
            let asked = DispatchTime.now().uptimeNanoseconds
            DispatchQueue.main.sync {}
            longest = max(longest, DispatchTime.now().uptimeNanoseconds - asked)
            usleep(5000)
        }
        return Double(longest) / 1e9
    }

    /// Clicks the real Stop button on the floating panel through the normal event queue and measures the answer.
    private static func clickStop(_ recorder: Recorder) async {
        guard let panel = NSApp.windows.first(where: { $0 is NSPanel && $0.frame.width == 680 }) else {
            SafetyLog.write("soak: FAILED, no recording panel"); exit(3)
        }
        if let content = panel.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: Recorder.rootDir.appendingPathComponent("hud.png"))
        }
        panel.ignoresMouseEvents = false
        let x: CGFloat = L.isEnglish ? panel.frame.width - 26 : 26
        let clicked = DispatchTime.now().uptimeNanoseconds
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 25), modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                NSApp.postEvent(event, atStart: false)
            }
        }
        let freeze = Task.detached(priority: .userInitiated) { longestFreeze(seconds: 3) }
        var answered: UInt64?
        for _ in 0..<1200 {
            if answered == nil, recorder.transitioning || !recorder.isRecording { answered = DispatchTime.now().uptimeNanoseconds }
            if !recorder.isRecording { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if let answered, !recorder.isRecording {
            SafetyLog.write(String(format: "soak: STOPPED, click answered in %.2f s, saved in %.2f s, status: %@",
                                   Double(answered - clicked) / 1e9, Double(now - clicked) / 1e9, recorder.status))
            let longest = await freeze.value
            let window = NSApp.windows.first { $0.title == "StudioRec" }
            if let content = window?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: Recorder.rootDir.appendingPathComponent("editor.png"))
            }
            SafetyLog.write(String(format: "soak: longest freeze after Stop %.2f s, window is %@", longest,
                                   window?.isVisible == true ? "back" : "MISSING"))
        } else {
            SafetyLog.write("soak: FAILED, Stop did not work")
        }
        SafetyLog.flush()
        exit(recorder.isRecording ? 4 : 0)
    }
}
#endif
