import AppKit
import SwiftUI

@MainActor
final class CameraBubble {
    weak var mic: MicMonitor?
    private weak var pipeline: LiveCameraPipeline?
    private var panel: NSPanel?
    private var lastOrigin: CGPoint?
    private var width: CGFloat = 220
    private let style = BubbleStyle()

    func show(pipeline: LiveCameraPipeline, shape: String = "circle", size: CGFloat = 220) {
        if self.pipeline === pipeline, panel != nil {
            update(shape: shape, size: size)
            return
        }
        hide()
        self.pipeline = pipeline
        style.circle = shape == "circle"
        width = max(1, size)

        let bounds = CGRect(origin: .zero, size: bubbleSize)
        let panel = NSPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let host = BubbleHostingView(rootView: CameraBubbleView(pipeline: pipeline, mic: mic ?? MicMonitor(), style: style))
        host.sizingOptions = []
        host.frame = bounds
        panel.contentView = host
        if let lastOrigin, NSScreen.screens.contains(where: { $0.visibleFrame.contains(lastOrigin) }) {
            panel.setFrameOrigin(lastOrigin)
        } else if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(CGPoint(x: frame.maxX - width - 40, y: frame.minY + 40))
        }
        self.panel = panel
        panel.orderFrontRegardless()
    }

    func update(shape: String, size: CGFloat? = nil) {
        style.circle = shape == "circle"
        if let size, size > 0 { width = size }
        if let panel, panel.frame.size != bubbleSize { panel.setContentSize(bubbleSize) }
    }

    private var bubbleSize: NSSize {
        NSSize(width: width, height: style.circle ? width : (width * 9 / 16).rounded())
    }

    func hide() {
        if let panel {
            lastOrigin = panel.frame.origin
            panel.orderOut(nil)
        }
        panel = nil
        pipeline = nil
    }
}

private final class BubbleStyle: ObservableObject {
    @Published var circle = true
}

private final class BubbleHostingView: NSHostingView<CameraBubbleView> {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

private struct CameraBubbleView: View {
    @ObservedObject var pipeline: LiveCameraPipeline
    @ObservedObject var mic: MicMonitor
    @ObservedObject var style: BubbleStyle

    var body: some View {
        GeometryReader { geometry in
            let roundness = style.circle ? min(geometry.size.width, geometry.size.height) / 2 : 24
            let shape = RoundedRectangle(cornerRadius: roundness, style: style.circle ? .circular : .continuous)
            ZStack {
                shape.fill(.black)
                if let frame = pipeline.previewImage {
                    Image(decorative: frame, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(.white.opacity(0.65), lineWidth: 2)
                shape.strokeBorder(.mint.opacity(mic.isHearingVoice ? 0.85 : 0), lineWidth: 3)
                    .shadow(color: .mint.opacity(mic.isHearingVoice ? 0.75 : 0), radius: 6)
                    .animation(.easeOut(duration: 0.18), value: mic.isHearingVoice)
            }
        }
        .accessibilityLabel(tr("תצוגת מצלמה", "Camera preview"))
    }
}
