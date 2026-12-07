import Foundation
import AVFoundation

/// מאזין למיקרופון כל הזמן ומציג עוצמה, כדי לראות שהוא עובד לפני ובזמן הקלטה.
final class MicMonitor: NSObject, ObservableObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    @Published var level: Float = 0
    @Published var deviceName = ""
    @Published var running = false

    private var session: AVCaptureSession?
    private let queue = DispatchQueue(label: "studiorec.mic.monitor")
    private var currentID = ""

    func start(deviceID: String) {
        if running && deviceID == currentID { return }
        stop()
        guard let dev = AVCaptureDevice(uniqueID: deviceID) ?? AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: dev) else { return }
        let s = AVCaptureSession()
        let out = AVCaptureAudioDataOutput()
        out.setSampleBufferDelegate(self, queue: queue)
        guard s.canAddInput(input), s.canAddOutput(out) else { return }
        s.addInput(input)
        s.addOutput(out)
        queue.async { s.startRunning() }
        session = s
        currentID = deviceID
        deviceName = dev.localizedName
        running = true
    }

    func stop() {
        let s = session
        queue.async { s?.stopRunning() }
        session = nil
        running = false
        level = 0
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let power = connection.audioChannels.map { $0.averagePowerLevel }.max() ?? -160
        let lvl = max(0, min(1, (power + 55) / 55))
        DispatchQueue.main.async {
            self.level = self.level * 0.55 + lvl * 0.45
        }
    }
}
