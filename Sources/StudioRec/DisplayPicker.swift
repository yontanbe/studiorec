import SwiftUI
import AppKit
@preconcurrency import ScreenCaptureKit

// MARK: - Display catalog (no permission required)

struct DisplayInfo: Identifiable, Hashable {
    /// String of CGDirectDisplayID: matches `Recorder.displayID` and `SCDisplay.displayID`.
    let id: String
    let displayID: CGDirectDisplayID
    let name: String
    let pixelWidth: Int
    let pixelHeight: Int
    let isMain: Bool

    /// Wrapped in LRM marks so RTL layouts do not reverse the digits.
    var resolution: String { "\u{200E}\(pixelWidth)×\(pixelHeight)\u{200E}" }

    func title(index: Int) -> String { "\(name)  \(resolution)" + (isMain ? "  (\(tr("ראשי", "main")))" : "") }
}

enum DisplayCatalog {
    /// Real display names (NSScreen.localizedName matched by CGDirectDisplayID) and pixel sizes.
    /// Main display first, then left to right.
    static func current() -> [DisplayInfo] {
        let mainID = CGMainDisplayID()
        let infos: [(DisplayInfo, CGFloat)] = NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let did = CGDirectDisplayID(number.uint32Value)
            let mode = CGDisplayCopyDisplayMode(did)
            let scale = max(1, screen.backingScaleFactor)
            let w = mode?.pixelWidth ?? Int(screen.frame.width * scale)
            let h = mode?.pixelHeight ?? Int(screen.frame.height * scale)
            let info = DisplayInfo(id: String(did), displayID: did, name: screen.localizedName,
                                   pixelWidth: w, pixelHeight: h, isMain: did == mainID)
            return (info, screen.frame.minX)
        }
        return infos.sorted { a, b in
            if a.0.isMain != b.0.isMain { return a.0.isMain }
            return a.1 < b.1
        }.map(\.0)
    }
}

// MARK: - Thumbnails

@MainActor
final class DisplayThumbnailer: ObservableObject {
    @Published private(set) var images: [String: CGImage] = [:]
    @Published private(set) var permitted = CGPreflightScreenCaptureAccess()
    private var busy = false

    /// One-shot capture of a small image per display. Never prompts: without permission it only updates `permitted`.
    func refresh() async {
        permitted = CGPreflightScreenCaptureAccess()
        guard permitted, !busy else { return }
        busy = true
        defer { busy = false }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return }
        var result: [String: CGImage] = [:]
        for display in content.displays {
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            let aspect = CGFloat(display.height) / max(1, CGFloat(display.width))
            config.width = 480
            config.height = max(2, Int(480 * aspect))
            config.showsCursor = false
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) {
                result[String(display.displayID)] = image
            }
        }
        if !result.isEmpty { images = result }
    }
}

// MARK: - Identify overlay

@MainActor
enum DisplayIdentifier {
    private static var panels: [NSPanel] = []

    /// Shows a big number on the given display for ~1.6 s. Click-through, closes itself.
    static func identify(displayID: CGDirectDisplayID, number: Int) {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }) else { return }
        let side = min(screen.frame.width, screen.frame.height) * 0.42
        let frame = NSRect(x: screen.frame.midX - side / 2, y: screen.frame.midY - side / 2, width: side, height: side)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: IdentifyBadge(number: number, size: side))
        panel.orderFrontRegardless()
        panels.append(panel)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            panel.orderOut(nil)
            panels.removeAll { $0 === panel }
        }
    }
}

private struct IdentifyBadge: View {
    let number: Int
    let size: CGFloat
    var body: some View {
        Text("\(number)")
            .font(.system(size: size * 0.62, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.16, style: .continuous).fill(Color.black.opacity(0.78)))
            .overlay(RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                .strokeBorder(Theme.accent, lineWidth: max(3, size * 0.02)))
    }
}

// MARK: - Picker view

/// Selectable thumbnail cards for every connected display, bound to `recorder.displayID`.
struct DisplayPickerView: View {
    @ObservedObject var recorder: Recorder
    @StateObject private var thumbs = DisplayThumbnailer()

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let notice = recorder.displayNotice {
                HStack(spacing: Theme.Space.sm) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                    Text(notice).font(Theme.Typo.caption).foregroundStyle(Theme.textPrimary)
                    Spacer(minLength: 0)
                    Button { recorder.displayNotice = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.srIcon(size: 22))
                        .accessibilityLabel(tr("סגור", "Dismiss"))
                }
                .padding(Theme.Space.sm)
                .srSurface(radius: Theme.Radius.sm)
            }
            if !thumbs.permitted {
                HStack(spacing: Theme.Space.sm) {
                    Image(systemName: "lock.shield").foregroundStyle(Theme.textSecondary)
                    Text(tr("כדי לראות תצוגה מקדימה של המסכים יש לאשר הקלטת מסך.",
                            "Grant Screen Recording permission to see live previews of your displays."))
                        .font(Theme.Typo.caption).foregroundStyle(Theme.textSecondary)
                    Spacer(minLength: 0)
                    // macOS lists an app under Screen Recording only after the app has asked once, so ask
                    // first (registers StudioRec in the list), then open the pane.
                    Button(tr("אשר הרשאה", "Grant access")) {
                        _ = CGRequestScreenCaptureAccess()
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.sr(.secondary, size: .small))
                    // The grant only takes effect after the app is reopened.
                    Button(tr("פתח מחדש", "Relaunch")) {
                        let config = NSWorkspace.OpenConfiguration()
                        config.createsNewApplicationInstance = true
                        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
                            DispatchQueue.main.async { NSApp.terminate(nil) }
                        }
                    }
                    .buttonStyle(.sr(.secondary, size: .small))
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130, maximum: 280), spacing: Theme.Space.md)],
                      alignment: .leading, spacing: Theme.Space.md) {
                ForEach(Array(recorder.displayInfos.enumerated()), id: \.element.id) { index, info in
                    card(info, number: index + 1)
                }
            }
            if recorder.displayInfos.isEmpty {
                Text(tr("לא נמצאו מסכים", "No displays found"))
                    .font(Theme.Typo.caption).foregroundStyle(Theme.textTertiary)
            }
        }
        .task {
            recorder.refreshDisplayInfos()
            // One-shot, then a slow refresh while visible and idle.
            while !Task.isCancelled {
                if !recorder.isRecording, NSApp.isActive { await thumbs.refresh() }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func card(_ info: DisplayInfo, number: Int) -> some View {
        let selected = recorder.displayID == info.id
        return VStack(alignment: .leading, spacing: Theme.Space.xs + 2) {
            ZStack(alignment: .topLeading) {
                thumbnail(for: info)
                    .aspectRatio(CGFloat(info.pixelWidth) / max(1, CGFloat(info.pixelHeight)), contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .background(Theme.well)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
                Text("\(number)")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.black.opacity(0.7)))
                    .padding(6)
                if selected {
                    VStack { Spacer(); HStack { Spacer(); Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Theme.accent).background(Circle().fill(.white).padding(2)).padding(6) } }
                }
            }
            HStack(spacing: Theme.Space.xs) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(info.name).font(Theme.Typo.subheading).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    Text(info.resolution + (info.isMain ? " · " + tr("ראשי", "Main") : ""))
                        .font(Theme.Typo.micro).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button {
                    DisplayIdentifier.identify(displayID: info.displayID, number: number)
                } label: {
                    Label(tr("זהה", "Identify"), systemImage: "number.square").labelStyle(.iconOnly)
                }
                .buttonStyle(.srIcon(size: 26))
                .srTooltip(tr("הצג מספר גדול על המסך הזה", "Show a big number on this display"))
                .accessibilityLabel(tr("זהה מסך", "Identify display"))
                .disabled(recorder.isRecording)
            }
        }
        .padding(Theme.Space.sm)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous).fill(selected ? Theme.accentSoft : Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
            .strokeBorder(selected ? Theme.accent : Theme.hairline, lineWidth: selected ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture { if !recorder.isRecording { recorder.displayID = info.id; recorder.selectedWindowID = "" } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityLabel("\(info.name) \(info.resolution)")
    }

    @ViewBuilder private func thumbnail(for info: DisplayInfo) -> some View {
        if let image = thumbs.images[info.id] {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
        } else {
            VStack(spacing: 4) {
                Image(systemName: "display").font(.system(size: 22)).foregroundStyle(Theme.textTertiary)
                if !thumbs.permitted {
                    Text(tr("אין הרשאה", "No permission")).font(Theme.Typo.micro).foregroundStyle(Theme.textTertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
