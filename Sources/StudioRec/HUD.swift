import SwiftUI
import AppKit

/// פאנל צף מעל המסך ליד המצלמה: מצב הקלטה, זמן, מד מיקרופון, פקודות מהירות וטלפרומפטר.
/// StudioRec מוחרג מלכידת המסך, אז הפאנל לא נכנס להקלטה.
@MainActor
final class RecordingHUDPanel {
    private var panel: NSPanel?

    func show(recorder: Recorder, mic: MicMonitor?) {
        hide()
        let size = NSSize(width: 640, height: 300)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: RecordingHUD(recorder: recorder, mic: mic ?? MicMonitor()))
        host.frame = NSRect(origin: .zero, size: size)
        p.contentView = host
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.maxY - size.height - 8))
        }
        p.orderFrontRegardless()
        panel = p
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}

struct RecordingHUD: View {
    @ObservedObject var recorder: Recorder
    @ObservedObject var mic: MicMonitor

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(recorder.isPaused ? Color.orange : Color.red)
                    .frame(width: 12, height: 12)
                    .shadow(color: .red, radius: recorder.isPaused ? 0 : 6)
                Text(recorder.isPaused ? tr("מושהה", "PAUSED") : "REC")
                    .font(.headline.weight(.heavy))
                Text(timeString(recorder.elapsed))
                    .font(.title3.monospacedDigit().weight(.semibold))
                VStack(alignment: .leading, spacing: 2) {
                    LevelMeter(level: mic.level).frame(width: 110, height: 8)
                    Text(mic.level > 0.08 ? tr("שומע אותך", "Hearing you") : tr("שקט", "Silent"))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                hudButton(recorder.isPaused ? "play.fill" : "pause.fill",
                          tr("השהה או המשך", "Pause or resume")) { Task { await recorder.togglePause() } }
                hudButton("scissors", tr("מחק את המשפט האחרון", "Cut the last sentence")) { recorder.addMarker("cut_prev") }
                hudButton("bookmark.fill", tr("סימנייה", "Bookmark")) { recorder.addMarker("mark") }
                hudButton("text.alignleft", tr("טלפרומפטר", "Teleprompter")) { recorder.showPrompter.toggle() }
                hudButton("stop.fill", tr("עצור הקלטה", "Stop recording"), tint: .red) { Task { await recorder.stop() } }
            }

            if recorder.showPrompter && !recorder.script.isEmpty {
                Teleprompter(text: recorder.script, offset: recorder.prompterOffset, fontSize: recorder.prompterFontSize)
                    .frame(height: 150)
                HStack(spacing: 12) {
                    Button { recorder.prompterRunning.toggle() } label: {
                        Image(systemName: recorder.prompterRunning ? "pause.circle" : "play.circle")
                    }
                    Button { recorder.prompterOffset = 0 } label: { Image(systemName: "backward.end") }
                    Image(systemName: "tortoise").font(.caption)
                    Slider(value: $recorder.prompterSpeed, in: 0.2...4).frame(width: 140)
                    Image(systemName: "hare").font(.caption)
                    Spacer()
                    Button { recorder.prompterFontSize = max(16, recorder.prompterFontSize - 2) } label: { Image(systemName: "textformat.size.smaller") }
                    Button { recorder.prompterFontSize = min(48, recorder.prompterFontSize + 2) } label: { Image(systemName: "textformat.size.larger") }
                }
                .buttonStyle(.borderless)
                .font(.callout)
            }

            if let f = recorder.flash {
                Text(f).font(.caption.weight(.semibold)).foregroundStyle(.yellow)
            }
        }
        .padding(14)
        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 18))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .environment(\.layoutDirection, L.isEnglish ? .leftToRight : .rightToLeft)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func hudButton(_ icon: String, _ help: String, tint: Color = .white, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 30)
                .background(.white.opacity(0.12), in: Circle())
                .foregroundStyle(tint)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

struct Teleprompter: View {
    let text: String
    let offset: CGFloat
    let fontSize: CGFloat

    var body: some View {
        GeometryReader { g in
            Text(text)
                .font(.system(size: fontSize, weight: .semibold))
                .multilineTextAlignment(.center)
                .lineSpacing(6)
                .frame(width: g.size.width)
                .fixedSize(horizontal: false, vertical: true)
                .offset(y: g.size.height * 0.3 - offset)
                .animation(.linear(duration: 0.2), value: offset)
        }
        .clipped()
        .overlay(alignment: .top) {
            Rectangle().fill(.yellow.opacity(0.5)).frame(height: 2).offset(y: 150 * 0.3 - 4)
        }
    }
}

struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.15))
                Capsule()
                    .fill(LinearGradient(colors: [.green, .green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                    .frame(width: g.size.width * CGFloat(level))
                    .mask(Capsule().frame(width: g.size.width))
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}
