import AppKit
import AVFoundation

/// בועת מצלמה צפה בפינת המסך בזמן הקלטה, כמו בלום. אפשר לגרור אותה.
@MainActor
final class CameraBubble {
    private var panel: NSPanel?

    func show(session: AVCaptureSession, size: CGFloat = 220) {
        hide()
        let rect = NSRect(x: 0, y: 0, width: size, height: size)
        let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .floating
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = DragView(frame: rect)
        view.wantsLayer = true
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = rect
        preview.cornerRadius = size / 2
        preview.masksToBounds = true
        preview.borderWidth = 4
        preview.borderColor = NSColor.white.cgColor
        if let c = preview.connection, c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = true
        }
        view.layer?.addSublayer(preview)
        p.contentView = view

        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: f.maxX - size - 40, y: f.minY + 40))
        }
        p.orderFrontRegardless()
        panel = p
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}

private final class DragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
}
