import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

struct BackgroundItem: Identifiable, Hashable {
    let url: URL
    let isUser: Bool
    var id: String { url.path }
    var label: String { BackgroundCatalog.label(for: url) }
}

enum BackgroundCatalog {
    private static let userKey = "userBackgroundPaths"
    private static let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic"]

    /// Bundle/Contents/Resources/Backgrounds, else <repo>/assets/backgrounds (swift run).
    static var bundledFolder: URL? {
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL { candidates.append(res.appendingPathComponent("Backgrounds", isDirectory: true)) }
        // Source tree: this file is <repo>/Sources/StudioRec/BackgroundGallery.swift.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(repo.appendingPathComponent("assets/backgrounds", isDirectory: true))
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("assets/backgrounds", isDirectory: true))
        return candidates.first { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    static func bundled() -> [BackgroundItem] {
        guard let folder = bundledFolder,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.filter { imageExts.contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted { a, b in
                // Studio set last, then alphabetical.
                let sa = a.hasPrefix("studio-"), sb = b.hasPrefix("studio-")
                return sa != sb ? !sa : a < b
            }
            .map { BackgroundItem(url: folder.appendingPathComponent($0), isUser: false) }
    }

    static func user() -> [BackgroundItem] {
        (UserDefaults.standard.stringArray(forKey: userKey) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { BackgroundItem(url: URL(fileURLWithPath: $0), isUser: true) }
    }

    static func addUser(_ path: String) {
        var list = UserDefaults.standard.stringArray(forKey: userKey) ?? []
        list.removeAll { $0 == path }
        list.insert(path, at: 0)
        UserDefaults.standard.set(Array(list.prefix(30)), forKey: userKey)
    }

    static func removeUser(_ path: String) {
        let list = (UserDefaults.standard.stringArray(forKey: userKey) ?? []).filter { $0 != path }
        UserDefaults.standard.set(list, forKey: userKey)
    }

    static func label(for url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        let names: [String: (String, String)] = [
            "bookshelf": ("ספרייה", "Bookshelf"), "bright-office": ("משרד מואר", "Bright office"),
            "city-night": ("עיר בלילה", "City night"), "concrete-minimal": ("בטון מינימלי", "Concrete"),
            "dark-spotlight": ("זרקור כהה", "Dark spotlight"), "green-garden": ("גן ירוק", "Green garden"),
            "podcast-studio": ("אולפן פודקאסט", "Podcast studio"), "sunset-glow": ("זוהר שקיעה", "Sunset glow"),
            "warm-bokeh": ("בוקה חם", "Warm bokeh"), "studio-control-room": ("חדר בקרה", "Control room"),
            "studio-foam-mic": ("מיקרופון וקצף", "Foam & mic"), "studio-on-air": ("On Air", "On Air"),
            "studio-softboxes": ("סופטבוקסים", "Softboxes"), "studio-white-cyc": ("רקע לבן", "White cyc")
        ]
        if let n = names[base] { return tr(n.0, n.1) }
        return base.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
    }
}

/// Small cached thumbnails via ImageIO: never decodes the full-size image on render.
@MainActor
final class BackgroundThumbs: ObservableObject {
    static let shared = BackgroundThumbs()
    @Published private(set) var images: [String: CGImage] = [:]
    private var loading: Set<String> = []

    func request(_ url: URL) {
        let key = url.path
        guard images[key] == nil, loading.insert(key).inserted else { return }
        Task.detached(priority: .utility) {
            let image = Self.makeThumbnail(url)
            await MainActor.run {
                if let image { self.images[key] = image }
                self.loading.remove(key)
            }
        }
    }

    nonisolated static func makeThumbnail(_ url: URL, maxPixel: Int = 288) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// Horizontal row of background images. Selecting one switches the live background to that image.
struct BackgroundGalleryView: View {
    @ObservedObject var recorder: Recorder
    @ObservedObject private var thumbs = BackgroundThumbs.shared
    @State private var items: [BackgroundItem] = []

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    addTile.id("gallery-add")
                    ForEach(items) { item in tile(item) }
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 1)
            }
            .frame(height: 92)
            .onAppear {
                reload()
                // RTL scroll views can open mid-content; always start at the "My image" tile.
                DispatchQueue.main.async { proxy.scrollTo("gallery-add", anchor: .leading) }
            }
        }
    }

    private func reload() { items = BackgroundCatalog.user() + BackgroundCatalog.bundled() }

    private var selectedPath: String? { recorder.liveBackground.mode == .image ? recorder.liveBackground.imagePath : nil }

    private var addTile: some View {
        Button {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let path = panel.url?.path else { return }
            BackgroundCatalog.addUser(path)
            reload()
            select(path)
        } label: {
            VStack(spacing: 4) {
                Image(systemName: "plus").font(.system(size: 16, weight: .medium))
                Text(tr("תמונה שלי", "My image")).font(Theme.Typo.micro)
            }
            .foregroundStyle(Theme.textSecondary)
            .frame(width: 112, height: 70)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous).fill(Theme.well))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                .strokeBorder(Theme.hairlineStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        }
        .buttonStyle(.plain)
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityLabel(tr("הוסף תמונת רקע", "Add background image"))
    }

    private func tile(_ item: BackgroundItem) -> some View {
        let selected = selectedPath == item.url.path
        return Button { select(item.url.path) } label: {
            VStack(alignment: .leading, spacing: 3) {
                ZStack {
                    Theme.well
                    if let image = thumbs.images[item.id] {
                        Image(decorative: image, scale: 1).resizable().scaledToFill()
                    }
                }
                .frame(width: 112, height: 63)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                    .strokeBorder(selected ? Theme.accent : Theme.hairline, lineWidth: selected ? 2 : 1))
                Text(item.label).font(Theme.Typo.micro).lineLimit(1)
                    .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                    .frame(width: 112, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .onAppear { thumbs.request(item.url) }
        .contextMenu {
            if item.isUser {
                Button(role: .destructive) { BackgroundCatalog.removeUser(item.url.path); reload() } label: {
                    Label(tr("הסר מהגלריה", "Remove from gallery"), systemImage: "trash")
                }
            }
        }
        .accessibilityLabel(item.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func select(_ path: String) {
        var cfg = recorder.liveBackground
        cfg.mode = .image
        cfg.imagePath = path
        recorder.updateLiveBackground(cfg)
    }
}
