import AVFoundation
import Foundation

// What keeps an hours-long recording safe when something else goes wrong. Nothing here needs the main thread.

/// 24-bit mono WAV whose header is correct on disk all the time, so a file cut short by a crash or a force quit plays
/// as it is. (AVAudioFile writes the length only when it is closed: until then the file claims to be empty.)
/// Past 4 GB, about 8 hours, the header becomes RF64, the standard 64-bit form of WAV.
/// Used from one serial queue.
final class WaveWriter {
    private static let headerSize = 80
    private let descriptor: Int32
    private let sampleRate: Int
    private let headerInterval: Int
    private(set) var dataBytes: UInt64
    private var bytesSinceHeader = 0
    private var packed = [UInt8]()

    init(url: URL, sampleRate: Int, startingBytes: UInt64 = 0) throws {
        self.sampleRate = sampleRate
        headerInterval = sampleRate * 3   // one second of audio
        dataBytes = startingBytes
        descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        guard descriptor >= 0 else { throw Self.posixError() }
        try writeHeader()
    }

    deinit {
        try? writeHeader()
        Darwin.close(descriptor)
    }

    func write(_ samples: UnsafePointer<Float>, count: Int) throws {
        guard count > 0 else { return }
        packed.removeAll(keepingCapacity: true)
        packed.reserveCapacity(count * 3)
        for index in 0..<count {
            let sample = samples[index]
            let clean = sample.isFinite ? max(-1, min(1, sample)) : 0
            let value = Int32((clean * 8_388_607).rounded())
            packed.append(UInt8(truncatingIfNeeded: value))
            packed.append(UInt8(truncatingIfNeeded: value >> 8))
            packed.append(UInt8(truncatingIfNeeded: value >> 16))
        }
        try write(packed, at: UInt64(Self.headerSize) + dataBytes)
        dataBytes += UInt64(packed.count)
        bytesSinceHeader += packed.count
        if bytesSinceHeader >= headerInterval { try writeHeader() }
    }

    func writeHeader() throws {
        try write(Self.header(dataBytes: dataBytes, sampleRate: sampleRate), at: 0)
        bytesSinceHeader = 0
    }

    static func header(dataBytes: UInt64, sampleRate: Int) -> [UInt8] {
        var bytes = [UInt8]()
        func text(_ value: String) { bytes += Array(value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { bytes += Array($0) } }
        let riffSize = dataBytes + UInt64(headerSize) - 8
        let large = riffSize > UInt64(UInt32.max)
        text(large ? "RF64" : "RIFF"); number(large ? UInt32.max : UInt32(riffSize)); text("WAVE")
        // Room for the 64-bit sizes is kept from the start, so the header can change form in place.
        text(large ? "ds64" : "JUNK"); number(UInt32(28))
        if large {
            number(riffSize); number(dataBytes); number(dataBytes / 3); number(UInt32(0))
        } else {
            bytes += [UInt8](repeating: 0, count: 28)
        }
        text("fmt "); number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(sampleRate)); number(UInt32(sampleRate * 3)); number(UInt16(3)); number(UInt16(24))
        text("data"); number(large ? UInt32.max : UInt32(dataBytes))
        return bytes
    }

    private func write(_ bytes: [UInt8], at offset: UInt64) throws {
        try bytes.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let count = pwrite(descriptor, raw.baseAddress! + done, raw.count - done, off_t(offset) + off_t(done))
                if count < 0 {
                    if errno == EINTR { continue }
                    throw Self.posixError()
                }
                done += count
            }
        }
    }

    private static func posixError() -> NSError {
        errno == ENOSPC ? NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
                        : NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

/// Measures how long the main thread takes to answer. When it falls behind during a recording, the live picture and
/// the sound meter stop sending it work until it recovers, so a click on Stop always gets its turn.
final class MainThreadWatch: @unchecked Sendable {
    static let shared = MainThreadWatch()

    private let queue = DispatchQueue(label: "studiorec.main.watch", qos: .userInitiated)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var pendingSince: UInt64?
    private var calmSince: UInt64 = 0
    private var shedding = false
    private var worstLag: Double = 0
    private var started: UInt64 = 0
    private var lastReport: UInt64 = 0

    /// True while the main thread is too busy for anything that is only cosmetic.
    var isOverloaded: Bool { lock.withLock { shedding } }

    func start() {
        queue.async { [self] in
            timer?.cancel()
            let now = DispatchTime.now().uptimeNanoseconds
            lock.withLock {
                pendingSince = nil; shedding = false; worstLag = 0; started = now; lastReport = now
            }
            SafetyLog.write("recording started")
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
            timer.setEventHandler { [weak self] in self?.check() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async { [self] in
            guard timer != nil else { return }
            report(DispatchTime.now().uptimeNanoseconds)
            SafetyLog.write("recording stopped")
            timer?.cancel()
            timer = nil
            lock.withLock { pendingSince = nil; shedding = false }
        }
    }

    private func check() {
        let now = DispatchTime.now().uptimeNanoseconds
        let (pending, overloaded) = lock.withLock { (pendingSince, shedding) }
        if let pending {
            let lag = Double(now - pending) / 1e9
            if lag > 0.7, !overloaded {
                lock.withLock { shedding = true }
                SafetyLog.write("main thread is behind, pausing the live picture")
            }
        } else {
            lock.withLock { pendingSince = now }
            DispatchQueue.main.async { [self] in
                let answered = DispatchTime.now().uptimeNanoseconds
                lock.withLock {
                    let lag = Double(answered - now) / 1e9
                    worstLag = max(worstLag, lag)
                    pendingSince = nil
                    if lag > 0.25 { calmSince = answered }
                    if shedding, answered - calmSince > 2_000_000_000 { shedding = false }
                }
            }
        }
        if now - lastReport > 60_000_000_000 { report(now) }
    }

    private func report(_ now: UInt64) {
        lastReport = now
        let lag = lock.withLock { () -> Double in
            let value = max(worstLag, pendingSince.map { Double(now - $0) / 1e9 } ?? 0)
            worstLag = 0
            return value
        }
        SafetyLog.write(String(format: "%.0f s, memory %.0f MB, cpu %.1f s, slowest main thread answer %.0f ms",
                               Double(now - started) / 1e9, Self.memoryMB(), Self.cpuSeconds(), lag * 1000))
    }

    static func memoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }
}

/// A small local log (one line a minute while recording) that tells what happened if a recording goes wrong.
enum SafetyLog {
    private static let queue = DispatchQueue(label: "studiorec.safety.log", qos: .utility)
    static let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/StudioRec/\(ProcessInfo.processInfo.environment["STUDIOREC_LOG_NAME"] ?? "recording").log")

    static func write(_ message: String) {
        let line = "\(Date().ISO8601Format()) \(message)\n"
        queue.async {
            let files = FileManager.default
            try? files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let size = (try? files.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if size > 1_000_000 {
                let old = url.appendingPathExtension("old")
                try? files.removeItem(at: old)
                try? files.moveItem(at: url, to: old)
            }
            if !files.fileExists(atPath: url.path) { files.createFile(atPath: url.path, contents: nil) }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }

    static func flush() { queue.sync {} }
}

/// Everything about the running recording that is not in the media files (markers, scenes, live background), saved as
/// it changes. A recording that ends in a crash gets its session.json from here.
enum RecordingCheckpoint {
    static let name = "recording.json"
    private static let queue = DispatchQueue(label: "studiorec.checkpoint", qos: .utility)

    static func save(_ meta: SessionMeta, in directory: URL) {
        queue.async {
            guard let data = try? JSONEncoder().encode(meta) else { return }
            try? data.write(to: directory.appendingPathComponent(name), options: .atomic)
        }
    }

    static func remove(from directory: URL) {
        queue.sync { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
    }

    /// Returns true when the directory held an unfinished recording whose details were restored.
    @discardableResult
    static func promote(in directory: URL) -> Bool {
        let source = directory.appendingPathComponent(name)
        let target = directory.appendingPathComponent("session.json")
        guard !FileManager.default.fileExists(atPath: target.path),
              let data = try? Data(contentsOf: source),
              (try? JSONDecoder().decode(SessionMeta.self, from: data)) != nil else { return false }
        return (try? FileManager.default.moveItem(at: source, to: target)) != nil
    }
}

/// Closes the open files without the main thread, for a quit request that arrives while the app is frozen.
final class EmergencyStop: @unchecked Sendable {
    static let shared = EmergencyStop()
    private let lock = NSLock()
    private var close: (@Sendable () async -> Void)?

    func arm(_ close: @escaping @Sendable () async -> Void) { lock.withLock { self.close = close } }
    func disarm() { lock.withLock { close = nil } }

    func run() async {
        let close = lock.withLock { () -> (@Sendable () async -> Void)? in
            defer { self.close = nil }
            return self.close
        }
        await close?()
    }
}

/// Waits for `operation`, but not longer than `seconds`: a step that never returns must not hold the Stop button.
func finishing(_ name: String, within seconds: Double,
               _ operation: @escaping @Sendable () async -> Error?) async -> Error? {
    do {
        let result = try await withTimeout(seconds: seconds) { Unchecked(value: await operation()) }
        return result.value
    } catch {
        SafetyLog.write("\(name) did not close within \(Int(seconds)) s")
        return error
    }
}
