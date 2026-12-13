import SwiftUI
import AppKit

extension RecSession {
    /// The file worth sharing: the exported video, else the best raw capture.
    var bestOutput: URL? {
        for name in ["final.mp4", "screen.mov", "camera_bg.mov", "camera.mov", "screen_001.mov", "camera_001.mov", "mic.wav"] where has(name) {
            return file(name)
        }
        return nil
    }
}

enum ShareActions {
    static func exists(_ url: URL?) -> Bool { url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    /// Shows the macOS share sheet anchored to `view` (or the key window's content view as a fallback).
    @MainActor static func share(_ url: URL, from view: NSView?) {
        guard exists(url) else { NSSound.beep(); return }
        let anchor = view ?? NSApp.keyWindow?.contentView
        guard let anchor else { return }
        let picker = NSSharingServicePicker(items: [url])
        let rect = view == nil ? NSRect(x: anchor.bounds.midX, y: anchor.bounds.midY, width: 1, height: 1) : anchor.bounds
        picker.show(relativeTo: rect, of: anchor, preferredEdge: .minY)
    }

    @MainActor static func reveal(_ url: URL) {
        if exists(url) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        else { NSWorkspace.shared.open(url.deletingLastPathComponent()) }
    }

    @MainActor static func open(_ url: URL) { if exists(url) { NSWorkspace.shared.open(url) } else { NSSound.beep() } }

    /// Puts the file itself on the pasteboard (paste into Finder, Mail, Slack...).
    @MainActor static func copyFile(_ url: URL) {
        guard exists(url) else { NSSound.beep(); return }
        let board = NSPasteboard.general
        board.clearContents()
        board.writeObjects([url as NSURL])
    }
}

/// Invisible NSView the share sheet anchors to.
private struct ShareAnchor: NSViewRepresentable {
    let box: AnchorBox
    func makeNSView(context: Context) -> NSView { let v = NSView(); box.view = v; return v }
    func updateNSView(_ nsView: NSView, context: Context) { box.view = nsView }
}

private final class AnchorBox { weak var view: NSView? }

/// "Share" button that opens the macOS share sheet for a file. Disabled with an explanation if the file is gone.
struct ShareButton: View {
    let url: URL?
    var title: String? = tr("שיתוף", "Share")
    var style: SRButtonKind = .secondary
    var size: SRButtonSize = .small

    @State private var box = AnchorBox()  // @State keeps one box per button instance
    @State private var missing = false

    var body: some View {
        Button {
            guard let url, ShareActions.exists(url) else { missing = true; return }
            let anchor = box.view
            MainActor.assumeIsolated { ShareActions.share(url, from: anchor) }
        } label: {
            if let title { Label(title, systemImage: "square.and.arrow.up") }
            else { Image(systemName: "square.and.arrow.up") }
        }
        .buttonStyle(.sr(style, size: size))
        .background(ShareAnchor(box: box))
        .disabled(url == nil)
        .srTooltip(url == nil ? tr("אין קובץ לשיתוף", "Nothing to share") : tr("שתף את ההקלטה", "Share this recording"))
        .accessibilityLabel(tr("שיתוף", "Share"))
        .alert(tr("הקובץ לא נמצא", "File not found"), isPresented: $missing) {
            Button(tr("אישור", "OK"), role: .cancel) {}
        } message: {
            Text(tr("ייתכן שהקובץ הועבר או נמחק. ייצא את ההקלטה מחדש.", "The file may have been moved or deleted. Export the recording again."))
        }
    }
}

/// Share / Reveal / Copy / Open for a session, as menu items. Use inside `.contextMenu { SessionActionItems(session:) }`
/// or inside a `Menu`. The share sheet from a context menu anchors to the window (no button to hang it on).
struct SessionActionItems: View {
    let session: RecSession
    var body: some View {
        let url = session.bestOutput
        let ok = ShareActions.exists(url)
        Button { if let url { ShareActions.share(url, from: nil) } } label: {
            Label(tr("שיתוף…", "Share…"), systemImage: "square.and.arrow.up")
        }.disabled(!ok)
        Button { if let url { ShareActions.open(url) } } label: {
            Label(tr("פתח", "Open"), systemImage: "play.rectangle")
        }.disabled(!ok)
        Button { ShareActions.reveal(url ?? session.url) } label: {
            Label(tr("הצג ב-Finder", "Reveal in Finder"), systemImage: "folder")
        }
        Button { if let url { ShareActions.copyFile(url) } } label: {
            Label(tr("העתק קובץ", "Copy file"), systemImage: "doc.on.doc")
        }.disabled(!ok)
    }
}

/// A compact "..." menu with the same actions, plus a real Share button next to it when `showShare` is set.
struct SessionActions: View {
    let session: RecSession
    var showShare = true

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            if showShare { ShareButton(url: session.bestOutput) }
            Menu {
                SessionActionItems(session: session)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(tr("עוד פעולות", "More actions"))
        }
    }
}
