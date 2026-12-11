import AppKit
import SwiftUI
import Darwin

// Load our bundled artwork directly: Launch Services can retain the previous app icon.
@MainActor
enum AppArtwork {
    static let icon: NSImage = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) { return image }
        return NSApp.applicationIconImage
    }()
}

// Supported Macs: Apple M2 and newer.
enum PlatformRequirements {
    static let summary = "macOS 14 Sonoma or later"
    // Every tier of this generation and newer is allowed: base, Pro, Max and Ultra.
    static let minimumChipGeneration = 2
    static var processors: String { String(localized: "Apple M\(String(minimumChipGeneration)) or a newer chip") }
    static var chip: String {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0 else { return "Unknown processor" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else { return "Unknown processor" }
        return String(cString: bytes)
    }
    static func supports(_ name: String) -> Bool {
        guard let range = name.range(of: #"\bM[0-9]+\b"#, options: .regularExpression),
              let generation = Int(name[range].dropFirst()) else { return false }
        return generation >= minimumChipGeneration
    }
    static func requireSupported() throws {
        guard supports(chip) else { throw GazeError.message(String(localized: "Locked Gaze requires \(processors). This Mac has: \(chip).")) }
    }
}

enum AppStoreLinks {
    static let appID = "6814174298"
    /// Opens the Mac App Store app directly on the review sheet for Locked Gaze.
    static let writeReview = URL(string: "macappstore://apps.apple.com/app/id\(appID)?action=write-review")!
}

/// Highlights of this version for What's New.
enum ReleaseNotes {
    struct Item { let symbol: String; let title: String; let detail: String }
    static let items = [
        Item(symbol: "figure.walk", title: String(localized: "Away"),
             detail: String(localized: "Choose Away when you step away, look at the dot in the middle of the screen and blink once. The call sees your avatar while your camera rests. Choose Pass-through or Locked Gaze to come back.")),
        Item(symbol: "switch.2", title: String(localized: "Away wherever you switch modes"),
             detail: String(localized: "Choose Away in the menu, the Mode and Camera panel, the widget or Control Center. If a microphone is in use, Locked Gaze reminds you to mute it in the call.")),
        Item(symbol: "eye", title: String(localized: "Natural Eye Movements"),
             detail: String(localized: "Choose it in Settings: your gaze stays on the camera but now and then moves a little, as people's eyes do, just below the camera or along a line of text. Settings can also show Browser mode.")),
        Item(symbol: "lock.shield", title: String(localized: "Kept only in memory"),
             detail: String(localized: "The Away avatar is never saved and is gone when you quit Locked Gaze. During Away, your call receives it like your live video.")),
    ]
    /// Once after an update; never on a first install or after a downgrade.
    static func shouldShow(lastLaunched: String?, current: String, launchedBefore: Bool) -> Bool {
        guard let lastLaunched else { return launchedBefore }
        return current.compare(lastLaunched, options: .numeric) == .orderedDescending
    }
}

enum MenuIcon {
    /// Off: outlined iris. Pass-through: outlined iris with a pupil. Locked Gaze: filled iris.
    /// Browser: an iris drawn as a small globe. Away: the walking figure, without the eye.
    static func image(mode: GazeMode) -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 18), flipped: false) { bounds in
            if mode == .away {
                let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
                guard let walk = NSImage(systemSymbolName: "figure.walk", accessibilityDescription: nil)?
                    .withSymbolConfiguration(configuration) else { return false }
                let size = walk.size
                walk.draw(in: NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                                     width: size.width, height: size.height))
                return true
            }
            NSColor.black.set()
            let eye = NSBezierPath()
            eye.move(to: NSPoint(x: 2, y: 9))
            eye.curve(to: NSPoint(x: 20, y: 9), controlPoint1: NSPoint(x: 7, y: 17), controlPoint2: NSPoint(x: 15, y: 17))
            eye.curve(to: NSPoint(x: 2, y: 9), controlPoint1: NSPoint(x: 15, y: 1), controlPoint2: NSPoint(x: 7, y: 1))
            eye.close(); eye.lineWidth = 1.5; eye.lineJoinStyle = .round; eye.stroke()
            let iris = NSBezierPath(ovalIn: NSRect(x: 7.5, y: 5.5, width: 7, height: 7))
            switch mode {
            case .off:
                iris.lineWidth = 1.4; iris.stroke()
            case .passThrough:
                iris.lineWidth = 1.4; iris.stroke()
                NSBezierPath(ovalIn: NSRect(x: 9.6, y: 7.6, width: 2.8, height: 2.8)).fill()
            case .lockedGaze:
                iris.fill()
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: NSRect(x: 9, y: 9, width: 2, height: 2)).fill()
            case .away:
                break
            case .browser:
                iris.lineWidth = 1.4; iris.stroke()
                let meridian = NSBezierPath(ovalIn: NSRect(x: 9.6, y: 5.5, width: 2.8, height: 7))
                meridian.lineWidth = 1; meridian.stroke()
                let equator = NSBezierPath()
                equator.move(to: NSPoint(x: 7.5, y: 9)); equator.line(to: NSPoint(x: 14.5, y: 9))
                equator.lineWidth = 1; equator.stroke()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Locked Gaze \(mode.title)"
        return image
    }
}

/// Opaque, adaptive surfaces keep the candy palette readable with reduced transparency.
enum CandyTheme {
    static func adaptive(_ name: String, light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: NSColor.Name(name)) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                           green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        }
    }
    static let window = adaptive("CandyWindow", light: 0xFFF8F4, dark: 0x1E1D1D)
    static let background = Color(nsColor: window)
    static let text = Color(nsColor: adaptive("CandyText", light: 0x1F1D1C, dark: 0xFFF5EF))
    static let secondary = Color(nsColor: adaptive("CandySecondary", light: 0x6B625D, dark: 0xC9BFBA))
    static let surface = Color(nsColor: adaptive("CandySurface", light: 0xFFFDFB, dark: 0x2A2827))
    static let blush = Color(nsColor: adaptive("CandyBlush", light: 0xFFE3D3, dark: 0x2E2522))
    static let apricot = Color(nsColor: adaptive("CandyApricot", light: 0xFDEADF, dark: 0x242121))
    /// The peach accent. It is a fill: text and symbols on it are dark.
    static let accent = Color(nsColor: adaptive("CandyAccent", light: 0xF7A982, dark: 0xF7A982))
    /// The accent for symbols on light surfaces, where the peach fill is too pale to read.
    static let accentInk = Color(nsColor: adaptive("CandyAccentInk", light: 0xE57B4F, dark: 0xF7A982))
    static let buttonText = Color(nsColor: adaptive("CandyButtonText", light: 0x1F1D1C, dark: 0x1F1D1C))
    static let line = Color(nsColor: adaptive("CandyLine", light: 0xF2D9CB, dark: 0x45403D))
}

struct CandyBackground: View {
    var body: some View {
        LinearGradient(colors: [CandyTheme.blush, CandyTheme.background, CandyTheme.apricot],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

struct CandyButtonStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            // A title too long for one line wraps; it is never cut off.
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18).padding(.vertical, 13)
            .frame(maxWidth: .infinity)
            .foregroundStyle(primary ? CandyTheme.buttonText : CandyTheme.text)
            .background(primary ? CandyTheme.accent : CandyTheme.surface,
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(CandyTheme.line, lineWidth: primary ? 0 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 14))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.5)
    }
}

struct PermissionView: View {
    let title: String
    let message: String
    let settingsTitle: String
    let openSettings: () -> Void
    let retry: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 14) {
                Image(nsImage: AppArtwork.icon)
                    .resizable().frame(width: 64, height: 64).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Locked Gaze").font(.system(size: 19, weight: .bold, design: .rounded))
                    Label("Private by design", systemImage: "lock.shield")
                        .font(.caption).foregroundStyle(CandyTheme.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.system(size: 25, weight: .bold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                Text(message).font(.system(size: 14)).lineSpacing(4)
                    .foregroundStyle(CandyTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: openSettings) {
                HStack {
                    Text(settingsTitle)
                    Spacer()
                    Image(systemName: "arrow.up.forward")
                }
            }.buttonStyle(CandyButtonStyle())
            HStack(spacing: 12) {
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                    .buttonStyle(CandyButtonStyle())
                Button("Check Again", action: retry).keyboardShortcut(.defaultAction)
                    .buttonStyle(CandyButtonStyle(primary: true))
            }
            Text("Your camera frames stay on your Mac.")
                .font(.caption).foregroundStyle(CandyTheme.secondary)
                .frame(maxWidth: .infinity)
        }
        .padding(28).frame(width: 440)
        .foregroundStyle(CandyTheme.text).tint(CandyTheme.accentInk)
        .background(CandyBackground())
    }
}

struct AboutView: View {
    /// Tighter spacing and a smaller icon, for the About tab of Settings.
    var compact = false
    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    private let githubURL = URL(string: "https://github.com/albond/locked-gaze")!

    var body: some View {
        VStack(spacing: compact ? 18 : 24) {
            VStack(spacing: compact ? 10 : 14) {
                Image(nsImage: AppArtwork.icon)
                    .resizable().frame(width: compact ? 88 : 112, height: compact ? 88 : 112)
                    .shadow(color: CandyTheme.accent.opacity(0.16), radius: 20, y: 8)
                    .accessibilityHidden(true)
                VStack(spacing: 7) {
                    Text("Locked Gaze")
                        .font(.system(size: compact ? 28 : 32, weight: .bold, design: .rounded))
                    Text("Keep your eyes on the conversation.")
                        .font(.system(size: 15)).foregroundStyle(CandyTheme.secondary)
                    Text("Version \(version)")
                        .font(.caption.weight(.medium)).foregroundStyle(CandyTheme.secondary)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(CandyTheme.surface, in: Capsule())
                }
            }

            // One row, or a column where the words are too long for it.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { features }
                VStack(spacing: 8) { features }
            }

            VStack(alignment: .leading, spacing: 14) {
                Label("Stay present. Stay yourself.", systemImage: "eye")
                    .font(.headline)
                Text("A little help with eye contact, so you can focus on the people on your screen.")
                    .font(.callout).foregroundStyle(CandyTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Rectangle().fill(CandyTheme.line).frame(height: 1).accessibilityHidden(true)
                Label("Your camera frames stay on your Mac.", systemImage: "checkmark.shield")
                    .font(.callout.weight(.medium))
                Text("No video uploads. No saved recordings: your Away avatar stays in memory until you quit.")
                    .font(.caption).foregroundStyle(CandyTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading)
            .background(CandyTheme.surface, in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(CandyTheme.line))

            VStack(spacing: 10) {
                Link(destination: githubURL) {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                        Text("Follow on GitHub").fontWeight(.semibold)
                        Spacer()
                        Image(systemName: "arrow.up.forward")
                    }
                }
                .buttonStyle(CandyButtonStyle(primary: true))
                .help("Open github.com/albond/locked-gaze in your browser")
                .accessibilityLabel("Follow Locked Gaze on GitHub")
                Text("Made for Mac by albond")
                    .font(.caption).foregroundStyle(CandyTheme.secondary)
            }
        }
        .padding(.horizontal, 32).padding(.top, compact ? 14 : 32).padding(.bottom, compact ? 24 : 32)
        .frame(width: compact ? nil : 460)
        .foregroundStyle(CandyTheme.text).tint(CandyTheme.accentInk)
        .background(CandyBackground())
    }

    @ViewBuilder private var features: some View {
        feature("On-device", symbol: "cpu")
        feature("Private", symbol: "lock.shield")
        feature("Offline", symbol: "wifi.slash")
    }
    private func feature(_ title: LocalizedStringKey, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.medium)).lineLimit(1).fixedSize()
            .padding(.horizontal, 12).padding(.vertical, 8)
            .foregroundStyle(CandyTheme.text)
            .background(CandyTheme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(CandyTheme.line))
    }
}

extension View {
    /// Scrolls when a longer translation makes the window's content taller than the screen.
    @MainActor func scrollsIfTallerThanScreen() -> some View {
        ViewThatFits(in: .vertical) {
            WholePoints { self }
            ScrollView { self }
        }
        .frame(maxHeight: (NSScreen.main?.visibleFrame.height ?? 800) - 40)
    }
}

/// Reports its content's height rounded up. Windows have whole heights: without this, content half
/// a point taller than its own window would start to scroll.
private struct WholePoints: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(proposal) ?? .zero
        return CGSize(width: size.width, height: size.height.rounded(.up))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: proposal)
    }
}

/// Keeps its window as tall as the SwiftUI content while the content changes, and on the screen.
private final class FollowingController<Content: View>: NSHostingController<Content> {
    override func viewDidLayout() {
        super.viewDidLayout()
        guard let window = view.window, let area = window.screen?.visibleFrame, window.frame.minY < area.minY else { return }
        let top = min(area.maxY, area.minY + window.frame.height)
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
    }
}

@MainActor
extension NSWindow {
    /// Shows `view` and follows its size. A plain hosting view takes its height once, so text that
    /// appears later, or a longer translation, would run out of the window.
    func followContent(_ view: some View) {
        let host = FollowingController(rootView: view)
        host.sizingOptions = .preferredContentSize
        contentViewController = host
    }
    /// Sizes the window to its SwiftUI content first, then centres it on the screen with the pointer.
    func centerOnActiveScreen() {
        if let content = contentView { setContentSize(content.fittingSize) }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main else { center(); return }
        let area = screen.visibleFrame
        setFrameOrigin(NSPoint(x: (area.midX - frame.width / 2).rounded(), y: (area.midY - frame.height / 2).rounded()))
    }
}
