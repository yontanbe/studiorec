import SwiftUI
import AppKit

// MARK: - StudioRec design system
//
// T3 Code look: pure-black canvas, #111 cards, white-8% hairlines, one blue-violet accent, red reserved for recording.
// Everything here is direction-agnostic (leading/trailing only) so Hebrew RTL mirrors correctly,
// and no letter-spacing is applied to Hebrew text.
//
// Quick reference
//   Tokens:        Theme.Space.*, Theme.Radius.*, Theme.Typo.*, Theme.accent, Theme.textPrimary ...
//   Surfaces:      .srCard()            padded glass card
//                  .srSurface()         unpadded surface (any shape of content)
//                  SRCard("Title", icon: "..") { ... }      titled card
//                  SRPanelHeader("Title", icon: "..") { trailing }    editor/inspector panel header
//   Buttons:       .buttonStyle(.srPrimary / .srSecondary / .srGhost / .srDestructive)
//                  .buttonStyle(.sr(.primary, size: .small, fullWidth: true))
//                  .buttonStyle(.srIcon(selected: false))     round/square icon buttons
//   Controls:      SRSegmented, SRBadge, SRKeycap, SRStatusDot, SRProgressBar, SRRecordButton
//   Navigation:    SRSidebarRow, SRSidebarSection
//   Misc:          SREmptyState, SRBackdrop, .srTooltip("..."), .srField(), .srHoverHighlight(), .srAnimated(value)

enum Theme {

    // MARK: Spacing / radii

    enum Space {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
    }

    enum Radius {
        static let xs: CGFloat = 6
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 12
        static let xl: CGFloat = 16
    }

    // MARK: Palette (T3 Code tokens: adaptive, dark-first)
    //
    // Dark: pure black canvas, #111 cards, #0a0a0a muted, white-alpha hairlines/hover.
    // Light: zinc scale. Primary: blue-violet (oklch ~264). No gradients, no heavy shadows.

    /// App canvas (window background). Dark #000 / light #fafafa.
    static let canvas = Color.srAdaptive(light: .srRGB(0.980, 0.980, 0.980), dark: .srRGB(0, 0, 0))
    /// Sidebar / deeper pane. Dark #0a0a0a / light zinc-50.
    static let canvasDeep = Color.srAdaptive(light: .srRGB(0.961, 0.961, 0.965), dark: .srRGB(0.039, 0.039, 0.039))
    /// Card fill. Dark #111 / light white.
    static let surface = Color.srAdaptive(light: .srRGB(1, 1, 1), dark: .srRGB(0.067, 0.067, 0.067))
    /// Raised element (buttons, chips, popovers). Dark #191a1d / light white.
    static let surfaceRaised = Color.srAdaptive(light: .srRGB(1, 1, 1), dark: .srRGB(0.098, 0.102, 0.114))
    /// Hover wash (accent: white 4% / zinc-100).
    static let surfaceHover = Color.srAdaptive(light: .srRGB(0.957, 0.957, 0.961), dark: NSColor(white: 1, alpha: 0.055))
    /// Pressed / active-row wash (white 8-11%).
    static let surfacePressed = Color.srAdaptive(light: .srRGB(0.894, 0.894, 0.906), dark: NSColor(white: 1, alpha: 0.10))
    /// Inset well (text fields, timeline lanes). Muted: white 3% / zinc-50.
    static let well = Color.srAdaptive(light: .srRGB(0.961, 0.961, 0.965), dark: NSColor(white: 1, alpha: 0.035))
    /// Hairlines. Dark white 8% / light zinc-200.
    static let hairline = Color.srAdaptive(light: .srRGB(0.894, 0.894, 0.906), dark: NSColor(white: 1, alpha: 0.08))
    /// Input borders (white 11% / zinc-300).
    static let hairlineStrong = Color.srAdaptive(light: .srRGB(0.831, 0.831, 0.847), dark: NSColor(white: 1, alpha: 0.14))

    /// Faint top inner highlight on cards.
    static let innerHighlight = Color.srAdaptive(light: NSColor(white: 1, alpha: 0.0), dark: NSColor(white: 1, alpha: 0.055))

    static let textPrimary = Color.srAdaptive(light: .srRGB(0.094, 0.094, 0.106), dark: .srRGB(0.945, 0.953, 0.969))
    static let textSecondary = Color.srAdaptive(light: .srRGB(0.443, 0.443, 0.478), dark: .srRGB(0.639, 0.639, 0.639))
    static let textTertiary = Color.srAdaptive(light: .srRGB(0.631, 0.631, 0.667), dark: .srRGB(0.450, 0.450, 0.450))

    /// The one accent: blue-violet.
    static let accent = Color.srAdaptive(light: .srRGB(0.17, 0.28, 0.84), dark: .srRGB(0.29, 0.40, 0.95))
    static let accentAlt = accent
    static var accentSoft: Color { accent.opacity(0.14) }
    /// Kept for API compatibility: effectively flat (T3 uses no heavy gradients).
    static var accentGradient: LinearGradient {
        LinearGradient(colors: [accent, accent], startPoint: .top, endPoint: .bottom)
    }

    static let success = Color.srAdaptive(light: .srRGB(0.02, 0.60, 0.41), dark: .srRGB(0.20, 0.80, 0.55))
    static let warning = Color.srAdaptive(light: .srRGB(0.85, 0.52, 0.05), dark: .srRGB(0.96, 0.69, 0.17))
    static let danger = Color.srAdaptive(light: .srRGB(0.86, 0.17, 0.24), dark: .srRGB(0.97, 0.38, 0.40))
    static let info = Color.srAdaptive(light: .srRGB(0.15, 0.39, 0.92), dark: .srRGB(0.38, 0.65, 0.98))
    /// Reserved for the record button / REC indicators.
    static let record = Color.srRGB(0.93, 0.27, 0.27)

    // MARK: Typography (system SF, calm and tight)

    enum Typo {
        static let display = Font.system(size: 24, weight: .semibold)
        static let title = Font.system(size: 18, weight: .semibold)
        static let heading = Font.system(size: 13.5, weight: .semibold)
        static let subheading = Font.system(size: 12.5, weight: .medium)
        static let body = Font.system(size: 13)
        static let bodyMedium = Font.system(size: 13, weight: .medium)
        static let caption = Font.system(size: 11.5)
        static let micro = Font.system(size: 10.5, weight: .medium)
        static let mono = Font.system(size: 11, weight: .regular, design: .monospaced)
        static func timer(_ size: CGFloat = 22) -> Font {
            Font.system(size: size, weight: .semibold).monospacedDigit()
        }
    }

    // MARK: Motion

    enum Motion {
        static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        /// Default spring for state changes (nil when Reduce Motion is on).
        static var spring: Animation? { reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.82) }
        static var snappy: Animation? { reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.86) }
        static var hover: Animation? { reduceMotion ? nil : .easeOut(duration: 0.14) }
    }
}

// MARK: - Color helpers

extension NSColor {
    static func srRGB(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
}

extension Color {
    static func srRGB(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    /// A colour that follows the effective appearance (light / dark).
    static func srAdaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}

// MARK: - Tone

enum SRTone {
    case neutral, accent, success, warning, danger, info, record

    var color: Color {
        switch self {
        case .neutral: return Theme.textSecondary
        case .accent: return Theme.accent
        case .success: return Theme.success
        case .warning: return Theme.warning
        case .danger: return Theme.danger
        case .info: return Theme.info
        case .record: return Theme.record
        }
    }
}

// MARK: - Motion helper

private struct SRAnimatedModifier<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    let value: V
    func body(content: Content) -> some View {
        content.animation(reduce ? nil : .spring(response: 0.38, dampingFraction: 0.82), value: value)
    }
}

extension View {
    /// Spring-animates changes of `value`, honouring Reduce Motion.
    func srAnimated<V: Equatable>(_ value: V) -> some View {
        modifier(SRAnimatedModifier(value: value))
    }

    /// Native tooltip.
    func srTooltip(_ text: String) -> some View {
        help(text)
    }
}

// MARK: - Surfaces

enum SRSurfaceStyle {
    /// Frosted glass: material + faint fill. Best for cards over the backdrop.
    case glass
    /// Plain translucent fill, no material (cheaper, good for dense lists).
    case flat
    /// Brighter, lifted, with a soft shadow (popovers, selected cards).
    case raised
    /// Recessed well (inputs, lanes).
    case inset
}

private struct SRSurfaceModifier: ViewModifier {
    let radius: CGFloat
    let style: SRSurfaceStyle
    let stroke: Color?

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }

    @ViewBuilder private var fill: some View {
        switch style {
        case .glass:
            shape.fill(Theme.surface)
        case .flat:
            shape.fill(Theme.surface)
        case .raised:
            shape.fill(Theme.surfaceRaised)
        case .inset:
            shape.fill(Theme.well)
        }
    }

    func body(content: Content) -> some View {
        content
            .background { fill }
            .overlay { shape.strokeBorder(stroke ?? Theme.hairline, lineWidth: 0.5) }
            .overlay {
                // 1px inner top highlight: subtle depth without shadows
                if style != .inset {
                    shape.inset(by: 0.5)
                        .strokeBorder(LinearGradient(colors: [Theme.innerHighlight, .clear], startPoint: .top, endPoint: .center), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .shadow(color: .black.opacity(style == .raised ? 0.18 : 0), radius: style == .raised ? 8 : 0, y: style == .raised ? 3 : 0)
    }
}

extension View {
    /// Surface background + hairline, no padding.
    func srSurface(radius: CGFloat = Theme.Radius.lg, style: SRSurfaceStyle = .glass, stroke: Color? = nil) -> some View {
        modifier(SRSurfaceModifier(radius: radius, style: style, stroke: stroke))
    }

    /// Padded glass card.
    func srCard(padding: CGFloat = Theme.Space.lg, radius: CGFloat = Theme.Radius.lg, style: SRSurfaceStyle = .glass, stroke: Color? = nil) -> some View {
        self.padding(padding).srSurface(radius: radius, style: style, stroke: stroke)
    }

    /// Hairline stroke of a rounded rect on top of the view.
    func srHairline(radius: CGFloat = Theme.Radius.md, color: Color = Theme.hairline) -> some View {
        overlay { RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(color, lineWidth: 0.5) }
    }

    /// Soft drop shadows.
    func srShadow(_ level: SRShadow = .soft) -> some View {
        switch level {
        case .soft: return shadow(color: .black.opacity(0.14), radius: 6, y: 2)
        case .lifted: return shadow(color: .black.opacity(0.26), radius: 14, y: 6)
        }
    }

    /// Text-field look for TextField / TextEditor / pickers.
    func srField(radius: CGFloat = Theme.Radius.sm) -> some View {
        self
            .textFieldStyle(.plain)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, 7)
            .srSurface(radius: radius, style: .inset)
    }

    /// Subtle hover wash behind any row/chip.
    func srHoverHighlight(radius: CGFloat = Theme.Radius.sm, active: Bool = false) -> some View {
        modifier(SRHoverModifier(radius: radius, active: active))
    }
}

enum SRShadow { case soft, lifted }

private struct SRHoverModifier: ViewModifier {
    let radius: CGFloat
    let active: Bool
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(active ? Theme.accentSoft : (hovering ? Theme.surfaceHover : .clear))
            }
            .onHover { h in
                withAnimation(Theme.Motion.hover) { hovering = h }
            }
    }
}

// MARK: - Titled card & panel header

/// Titled glass card: small icon + title (+ optional trailing view), then content.
struct SRCard<Trailing: View, Content: View>: View {
    let title: String
    let icon: String?
    let trailing: Trailing
    let content: Content

    init(_ title: String, icon: String? = nil,
         @ViewBuilder trailing: () -> Trailing,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(spacing: Theme.Space.sm) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 18)
                }
                Text(title)
                    .font(Theme.Typo.heading)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.Space.sm)
                trailing
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .srCard()
    }
}

extension SRCard where Trailing == EmptyView {
    init(_ title: String, icon: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title, icon: icon, trailing: { EmptyView() }, content: content)
    }
}

/// Premiere-style panel header: icon + title, trailing accessory, hairline below.
struct SRPanelHeader<Trailing: View>: View {
    let title: String
    let icon: String?
    let trailing: Trailing

    init(_ title: String, icon: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.icon = icon
        self.trailing = trailing()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.sm) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                }
                Text(title)
                    .font(Theme.Typo.subheading)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: Theme.Space.sm)
                trailing
            }
            .padding(.horizontal, Theme.Space.md)
            .frame(height: 36)
            SRDivider()
        }
    }
}

extension SRPanelHeader where Trailing == EmptyView {
    init(_ title: String, icon: String? = nil) {
        self.init(title, icon: icon, trailing: { EmptyView() })
    }
}

/// 0.5pt separator. Horizontal by default.
struct SRDivider: View {
    var vertical = false
    var body: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(width: vertical ? 0.5 : nil, height: vertical ? nil : 0.5)
    }
}

/// Small section label used inside cards / inspectors.
struct SRSectionLabel: View {
    let text: String
    // Observes the language so tracking/uppercase flip immediately (Hebrew gets neither).
    @AppStorage(L.key) private var uiLang = "he"
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(Theme.Typo.micro)
            .foregroundStyle(Theme.textTertiary)
            .tracking(uiLang == "en" ? 0.6 : 0)
            .textCase(uiLang == "en" ? .uppercase : nil)
    }
}

// MARK: - Backdrop

/// Window canvas: flat (T3: pure black in dark, #fafafa in light).
struct SRBackdrop: View {
    var body: some View {
        Theme.canvas
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

// MARK: - Buttons

enum SRButtonKind { case primary, secondary, ghost, destructive }
enum SRButtonSize {
    case small, regular, large

    var font: Font {
        switch self {
        case .small: return .system(size: 11.5, weight: .semibold)
        case .regular: return .system(size: 12.5, weight: .semibold)
        case .large: return .system(size: 14, weight: .semibold)
        }
    }
    var hPad: CGFloat { self == .small ? 10 : (self == .regular ? 14 : 18) }
    var vPad: CGFloat { self == .small ? 5 : (self == .regular ? 8 : 11) }
    var radius: CGFloat { self == .small ? Theme.Radius.xs + 1 : (self == .regular ? Theme.Radius.sm + 1 : Theme.Radius.md) }
}

struct SRButtonStyle: ButtonStyle {
    var kind: SRButtonKind = .secondary
    var size: SRButtonSize = .regular
    var fullWidth = false

    func makeBody(configuration: Configuration) -> some View {
        SRButtonBody(configuration: configuration, kind: kind, size: size, fullWidth: fullWidth)
    }
}

private struct SRButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: SRButtonKind
    let size: SRButtonSize
    let fullWidth: Bool

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    private var pressed: Bool { configuration.isPressed }

    private var foreground: Color {
        switch kind {
        case .primary: return .white
        case .secondary: return Theme.textPrimary
        case .ghost: return hovering ? Theme.textPrimary : Theme.textSecondary
        case .destructive: return Theme.danger
        }
    }

    @ViewBuilder private var background: some View {
        let shape = RoundedRectangle(cornerRadius: size.radius, style: .continuous)
        switch kind {
        case .primary:
            shape.fill(Theme.accent)
                .overlay { shape.fill(.white.opacity(pressed ? 0 : (hovering ? 0.10 : 0))) }
                .overlay { shape.fill(.black.opacity(pressed ? 0.14 : 0)) }
        case .secondary:
            shape.fill(pressed ? Theme.surfacePressed : (hovering ? Theme.surfaceHover : Theme.surfaceRaised))
                .overlay { shape.strokeBorder(Theme.hairline, lineWidth: 0.5) }
        case .ghost:
            shape.fill(pressed ? Theme.surfacePressed : (hovering ? Theme.surfaceHover : .clear))
        case .destructive:
            shape.fill(Theme.danger.opacity(pressed ? 0.30 : (hovering ? 0.24 : 0.14)))
                .overlay { shape.strokeBorder(Theme.danger.opacity(0.35), lineWidth: 0.5) }
        }
    }

    var body: some View {
        configuration.label
            .font(size.font)
            .foregroundStyle(foreground)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .padding(.horizontal, size.hPad)
            .padding(.vertical, size.vPad)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background { background }
            .contentShape(RoundedRectangle(cornerRadius: size.radius, style: .continuous))
            .scaleEffect(pressed && !Theme.Motion.reduceMotion ? 0.97 : 1)
            .opacity(isEnabled ? 1 : 0.42)
            .animation(Theme.Motion.hover, value: hovering)
            .animation(Theme.Motion.snappy, value: pressed)
            .onHover { hovering = $0 }
    }
}

extension ButtonStyle where Self == SRButtonStyle {
    static var srPrimary: SRButtonStyle { SRButtonStyle(kind: .primary) }
    static var srSecondary: SRButtonStyle { SRButtonStyle(kind: .secondary) }
    static var srGhost: SRButtonStyle { SRButtonStyle(kind: .ghost) }
    static var srDestructive: SRButtonStyle { SRButtonStyle(kind: .destructive) }
    static func sr(_ kind: SRButtonKind, size: SRButtonSize = .regular, fullWidth: Bool = false) -> SRButtonStyle {
        SRButtonStyle(kind: kind, size: size, fullWidth: fullWidth)
    }
}

/// Icon-only button: circular, hover wash, optional selected / tinted state.
struct SRIconButtonStyle: ButtonStyle {
    var size: CGFloat = 28
    var selected = false
    var tint: Color? = nil
    var circle = true

    func makeBody(configuration: Configuration) -> some View {
        SRIconButtonBody(configuration: configuration, size: size, selected: selected, tint: tint, circle: circle)
    }
}

private struct SRIconButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let size: CGFloat
    let selected: Bool
    let tint: Color?
    let circle: Bool

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        let pressed = configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: circle ? size / 2 : Theme.Radius.sm, style: .continuous)
        configuration.label
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(tint ?? (selected ? Theme.accent : (hovering ? Theme.textPrimary : Theme.textSecondary)))
            .frame(width: size, height: size)
            .background {
                shape.fill(selected ? Theme.accentSoft : (pressed ? Theme.surfacePressed : (hovering ? Theme.surfaceHover : Theme.surface)))
            }
            .overlay { shape.strokeBorder(selected ? Theme.accent.opacity(0.45) : Theme.hairline, lineWidth: 0.5) }
            .contentShape(shape)
            .scaleEffect(pressed && !Theme.Motion.reduceMotion ? 0.92 : 1)
            .opacity(isEnabled ? 1 : 0.4)
            .animation(Theme.Motion.hover, value: hovering)
            .animation(Theme.Motion.snappy, value: pressed)
            .onHover { hovering = $0 }
    }
}

extension ButtonStyle where Self == SRIconButtonStyle {
    static var srIcon: SRIconButtonStyle { SRIconButtonStyle() }
    static func srIcon(size: CGFloat = 28, selected: Bool = false, tint: Color? = nil, circle: Bool = true) -> SRIconButtonStyle {
        SRIconButtonStyle(size: size, selected: selected, tint: tint, circle: circle)
    }
}

/// Press-scale + hover-lift for custom tile buttons (cards you click). Keeps your own label visuals.
struct SRTileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SRTileBody(configuration: configuration)
    }
}

private struct SRTileBody: View {
    let configuration: ButtonStyleConfiguration
    @State private var hovering = false
    var body: some View {
        configuration.label
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed && !Theme.Motion.reduceMotion ? 0.97 : 1)
            .brightness(hovering && !configuration.isPressed ? 0.05 : 0)
            .animation(Theme.Motion.snappy, value: configuration.isPressed)
            .animation(Theme.Motion.hover, value: hovering)
            .onHover { hovering = $0 }
    }
}

extension ButtonStyle where Self == SRTileButtonStyle {
    static var srTile: SRTileButtonStyle { SRTileButtonStyle() }
}

// MARK: - Badges, keycaps, status

/// Pill badge.
struct SRBadge: View {
    let text: String
    var icon: String? = nil
    var tone: SRTone = .neutral
    var prominent = false

    init(_ text: String, icon: String? = nil, tone: SRTone = .neutral, prominent: Bool = false) {
        self.text = text
        self.icon = icon
        self.tone = tone
        self.prominent = prominent
    }

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon).font(.system(size: 9.5, weight: .bold))
            }
            Text(text).font(Theme.Typo.micro).lineLimit(1)
        }
        .foregroundStyle(prominent ? Color.white : tone.color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background {
            Capsule().fill(prominent ? tone.color.opacity(0.92) : tone.color.opacity(0.14))
        }
        .overlay { Capsule().strokeBorder(tone.color.opacity(prominent ? 0 : 0.30), lineWidth: 0.5) }
        .fixedSize()
    }
}

/// Keyboard shortcut cap, e.g. SRKeycap("⇧⌘R").
struct SRKeycap: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        // Shortcuts are always LTR ("⇧⌘R"), even inside a Hebrew layout.
        Text(L.ltr(text))
            .font(.system(size: 10.5, weight: .medium, design: .rounded))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.surfaceHover, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5) }
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityLabel(text)
    }
}

/// Status dot with an optional soft halo.
struct SRStatusDot: View {
    var tone: SRTone
    var size: CGFloat = 8
    var halo = false
    var body: some View {
        ZStack {
            if halo {
                Circle().fill(tone.color.opacity(0.28)).frame(width: size * 2.1, height: size * 2.1)
            }
            Circle().fill(tone.color).frame(width: size, height: size)
        }
        .frame(width: halo ? size * 2.1 : size, height: halo ? size * 2.1 : size)
    }
}

// MARK: - Segmented control

struct SRSegment<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    var icon: String? = nil
    var id: Value { value }
    init(_ value: Value, _ title: String, icon: String? = nil) {
        self.value = value
        self.title = title
        self.icon = icon
    }
}

/// Pill segmented control with a sliding highlight.
struct SRSegmented<Value: Hashable>: View {
    @Binding var selection: Value
    let segments: [SRSegment<Value>]
    var compact = false

    @Namespace private var ns
    @State private var hoveredID: Value?

    init(selection: Binding<Value>, segments: [SRSegment<Value>], compact: Bool = false) {
        self._selection = selection
        self.segments = segments
        self.compact = compact
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(segments) { seg in
                let isOn = seg.value == selection
                Button {
                    withAnimation(Theme.Motion.spring) { selection = seg.value }
                } label: {
                    HStack(spacing: 5) {
                        if let icon = seg.icon {
                            Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                        }
                        Text(seg.title)
                            .font(.system(size: compact ? 11 : 12, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isOn ? Theme.textPrimary : (hoveredID == seg.value ? Theme.textPrimary.opacity(0.85) : Theme.textSecondary))
                    .padding(.horizontal, compact ? 9 : 12)
                    .padding(.vertical, compact ? 4 : 6)
                    .frame(maxWidth: .infinity)
                    .background {
                        if isOn {
                            RoundedRectangle(cornerRadius: Theme.Radius.sm - 1, style: .continuous)
                                .fill(Theme.surfaceRaised)
                                .overlay {
                                    RoundedRectangle(cornerRadius: Theme.Radius.sm - 1, style: .continuous)
                                        .strokeBorder(Theme.hairlineStrong.opacity(0.6), lineWidth: 0.5)
                                }
                                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                                .matchedGeometryEffect(id: "seg-highlight", in: ns)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { h in hoveredID = h ? seg.value : (hoveredID == seg.value ? nil : hoveredID) }
            }
        }
        .padding(2)
        .background(Theme.well, in: RoundedRectangle(cornerRadius: Theme.Radius.sm + 1, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: Theme.Radius.sm + 1, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5) }
    }
}

// MARK: - Sidebar

/// Sectioned sidebar row with hover + selected states.
struct SRSidebarRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    var isSelected = false
    var iconTint: Color? = nil
    var trailing: AnyView? = nil

    @State private var hovering = false

    init(icon: String, title: String, subtitle: String? = nil, isSelected: Bool = false,
         iconTint: Color? = nil, trailing: AnyView? = nil) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.iconTint = iconTint
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: Theme.Space.sm + 2) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(iconTint ?? (isSelected ? Theme.textPrimary : Theme.textSecondary))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textPrimary.opacity(0.88))
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if let trailing { trailing }
        }
        .padding(.horizontal, Theme.Space.sm + 2)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                .fill(isSelected ? Theme.surfacePressed : (hovering ? Theme.surfaceHover : .clear))
        }
        .contentShape(Rectangle())
        .onHover { h in withAnimation(Theme.Motion.hover) { hovering = h } }
        .srAnimated(isSelected)
    }
}

/// Sidebar section: small caption + count.
struct SRSidebarSection: View {
    let title: String
    var count: Int? = nil
    init(_ title: String, count: Int? = nil) {
        self.title = title
        self.count = count
    }
    var body: some View {
        HStack(spacing: 6) {
            SRSectionLabel(title)
            if let count {
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Theme.textTertiary)
            }
            Spacer()
        }
        .padding(.horizontal, Theme.Space.sm + 2)
        .padding(.top, Theme.Space.md)
        .padding(.bottom, Theme.Space.xs)
    }
}

// MARK: - Progress

/// Determinate (value 0...1) or indeterminate (value nil) slim progress bar.
struct SRProgressBar: View {
    var value: Double? = nil
    var tint: Color = Theme.accent
    var height: CGFloat = 5

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.well)
                if let value {
                    Capsule()
                        .fill(tint)
                        .frame(width: max(height, geo.size.width * CGFloat(min(1, max(0, value)))))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: value)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { ctx in
                        let t = reduceMotion ? 0.3 : ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                        let w = geo.size.width * 0.38
                        Capsule()
                            .fill(LinearGradient(colors: [tint.opacity(0.25), tint, tint.opacity(0.25)],
                                                 startPoint: .leading, endPoint: .trailing))
                            .frame(width: w)
                            .offset(x: -w + (geo.size.width + w) * CGFloat(t))
                    }
                    .clipShape(Capsule())
                }
            }
        }
        .frame(height: height)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("התקדמות", "Progress"))
        .accessibilityValue(value.map { "\(Int((min(1, max(0, $0)) * 100).rounded()))%" } ?? tr("בעיבוד", "In progress"))
    }
}

// MARK: - Record button

/// Large animated record / stop button. Morphs circle -> rounded square, pulses a halo while recording.
struct SRRecordButton: View {
    let isRecording: Bool
    var size: CGFloat = 84
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ZStack {
                if isRecording {
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { ctx in
                        let phase = reduceMotion ? 0.0 : ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
                        Circle()
                            .stroke(Theme.record.opacity((1 - phase) * 0.55), lineWidth: 2)
                            .frame(width: size, height: size)
                            .scaleEffect(1 + 0.42 * phase)
                    }
                }

                Circle()
                    .fill(Theme.surfaceRaised)
                    .frame(width: size, height: size)
                    .overlay { Circle().strokeBorder(hovering ? Theme.hairlineStrong : Theme.hairline, lineWidth: 1) }

                RoundedRectangle(cornerRadius: isRecording ? size * 0.10 : size * 0.5, style: .continuous)
                    .fill(Theme.record)
                    .frame(width: isRecording ? size * 0.34 : size * 0.68, height: isRecording ? size * 0.34 : size * 0.68)
            }
            .frame(width: size * 1.5, height: size * 1.5)
            .contentShape(Circle())
        }
        .buttonStyle(SRRecordPressStyle())
        .accessibilityLabel(isRecording ? tr("עצור הקלטה", "Stop recording") : tr("התחל הקלטה", "Start recording"))
        .onHover { h in withAnimation(Theme.Motion.hover) { hovering = h } }
        .animation(Theme.Motion.spring, value: isRecording)
    }
}

private struct SRRecordPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !Theme.Motion.reduceMotion ? 0.94 : 1)
            .animation(Theme.Motion.snappy, value: configuration.isPressed)
    }
}

// MARK: - Empty state

struct SREmptyState: View {
    let icon: String
    let title: String
    var message: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .fill(Theme.surface)
                    .frame(width: 56, height: 56)
                    .overlay { RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5) }
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(Theme.textSecondary)
            }
            Text(title)
                .font(Theme.Typo.heading)
                .foregroundStyle(Theme.textPrimary)
                .multilineTextAlignment(.center)
            if let message {
                Text(message)
                    .font(Theme.Typo.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 320)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.sr(.primary, size: .small))
                    .padding(.top, Theme.Space.xs)
            }
        }
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Toolbar & composer bar (T3-style structure)

/// Thin top toolbar of a main pane: leading title area, trailing actions, hairline below.
struct SRTopBar<Leading: View, Trailing: View>: View {
    let leading: Leading
    let trailing: Trailing
    /// The window's traffic lights sit at the physical top-left. In an RTL layout that corner belongs to the
    /// trailing edge of the detail pane, so the bar keeps clear of it.
    var reservesWindowControls = false
    @Environment(\.layoutDirection) private var direction

    init(reservesWindowControls: Bool = false, @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        self.reservesWindowControls = reservesWindowControls
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.sm) {
                leading
                Spacer(minLength: Theme.Space.md)
                trailing
            }
            .padding(.horizontal, Theme.Space.lg)
            .padding(.trailing, reservesWindowControls && direction == .rightToLeft ? 72 : 0)
            .frame(height: 44)
            SRDivider()
        }
        .background(Theme.canvas)
    }
}

private struct SRComposerModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm + 2)
            .srSurface(radius: Theme.Radius.xl, style: .flat, stroke: Theme.hairlineStrong)
            .shadow(color: .black.opacity(0.16), radius: 8, y: 2)
    }
}

extension View {
    /// Composer-style bottom control bar: rounded #111 capsule-ish card with hairline.
    func srComposer() -> some View { modifier(SRComposerModifier()) }
}

// MARK: - Chip

private struct SRChipModifier: ViewModifier {
    let isOn: Bool
    let radius: CGFloat
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .foregroundStyle(isOn ? Theme.textPrimary : Theme.textSecondary)
            .background {
                shape.fill(isOn ? Theme.surfacePressed : (hovering ? Theme.surfaceHover : Theme.well))
            }
            .overlay { shape.strokeBorder(isOn ? Theme.accent.opacity(0.7) : Theme.hairline, lineWidth: isOn ? 1 : 0.5) }
            .contentShape(shape)
            .onHover { h in withAnimation(Theme.Motion.hover) { hovering = h } }
            .animation(Theme.Motion.snappy, value: isOn)
    }
}

extension View {
    /// Selectable chip look (background mode, gradient swatch, option tiles).
    func srChip(isOn: Bool, radius: CGFloat = Theme.Radius.sm) -> some View {
        modifier(SRChipModifier(isOn: isOn, radius: radius))
    }
}

// MARK: - Recording indicator

/// Pulsing red dot + timer, for top bars. Timer is an LTR island so digits never reorder.
struct SRRecIndicator: View {
    let isPaused: Bool
    let timeText: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            TimelineView(.animation(minimumInterval: 1.0 / 20, paused: isPaused || reduceMotion)) { ctx in
                let phase = (isPaused || reduceMotion) ? 0.0 : ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                ZStack {
                    Circle()
                        .fill((isPaused ? Theme.warning : Theme.record).opacity((1 - phase) * 0.4))
                        .frame(width: 8, height: 8)
                        .scaleEffect(1 + 1.4 * phase)
                    Circle().fill(isPaused ? Theme.warning : Theme.record).frame(width: 8, height: 8)
                }
                .frame(width: 18, height: 18)
            }
            Text(timeText)
                .font(Theme.Typo.timer(14))
                .foregroundStyle(isPaused ? Theme.warning : Theme.textPrimary)
                .ltrIsland()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Theme.record.opacity(isPaused ? 0 : 0.10), in: Capsule())
        .overlay { Capsule().strokeBorder((isPaused ? Theme.warning : Theme.record).opacity(0.35), lineWidth: 0.5) }
    }
}
