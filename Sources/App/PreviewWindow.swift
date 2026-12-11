import AppKit
import Combine
import OSLog
import SwiftUI

/// Shows a pixel buffer through its IOSurface and keeps the buffer alive while it is on screen.
final class VideoLayerView: NSView {
    private let video = CALayer()
    private var shown: CVPixelBuffer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        video.contentsGravity = .resizeAspect
        video.cornerRadius = PreviewView.cornerRadius
        video.cornerCurve = .continuous
        video.actions = ["contents": NSNull()]
        layer = video
        wantsLayer = true
        // AppKit syncs the layer's masksToBounds with clipsToBounds, which is off by default since macOS 14.
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ buffer: CVPixelBuffer?) {
        video.contents = buffer.flatMap { CVPixelBufferGetIOSurface($0)?.takeUnretainedValue() }
        shown = buffer
    }
}

@MainActor
final class PreviewModel: ObservableObject {
    enum Status: Equatable { case starting, live, failed(String) }
    @Published var cameras: [CameraChoice] = []
    @Published var selectedID: String?
    @Published var canSelect = true
    @Published var mode = GazeMode.off
    @Published var status = Status.starting
    /// The right pane plays the Away avatar instead of the corrected camera.
    @Published var showsAway = false
    /// An Away avatar has been built, so the right pane can play it.
    @Published var awayAvailable = false
    /// The avatar this window asked for is being made, from the notice before the dot to the end.
    @Published var makingAway = false
    /// The virtual camera is blocked, so calls get the view only in Browser mode.
    @Published var browserOnly = false
    var select: (String?) -> Void = { _ in }
    /// Away was chosen before there is an avatar: make one.
    var makeAway: () -> Void = {}
}

struct PreviewView: View {
    static let cornerRadius: CGFloat = 18
    @ObservedObject var model: PreviewModel
    let original: VideoLayerView
    let corrected: VideoLayerView

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            // The pickers sit beside the description, or below it where the words are too long.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    icon
                    VStack(alignment: .leading, spacing: 4) { heading; description }
                        .frame(minWidth: 280, idealWidth: 280, maxWidth: .infinity, alignment: .leading)
                    viewPicker
                    cameraPicker
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 14) { icon; VStack(alignment: .leading, spacing: 4) { heading; description } }
                    HStack(spacing: 14) { viewPicker; cameraPicker }
                }
            }
            HStack(spacing: 18) {
                pane(original, title: "Original", symbol: "camera", highlighted: false)
                pane(corrected, title: model.showsAway ? "Away" : "Locked Gaze", symbol: model.showsAway ? "figure.stand" : "eye.fill", highlighted: true)
            }
            // The texts say left and right, so the panes keep their sides in every language.
            .environment(\.layoutDirection, .leftToRight)
            .overlay { status }
            Label("Preview frames stay on your Mac and are never saved.", systemImage: "checkmark.shield")
                .font(.caption).foregroundStyle(CandyTheme.secondary)
                .frame(maxWidth: .infinity)
        }
        .padding(28)
        .frame(minWidth: 760, maxWidth: .infinity, minHeight: 380, maxHeight: .infinity)
        .foregroundStyle(CandyTheme.text).tint(CandyTheme.accentInk)
        .background(CandyBackground().ignoresSafeArea())
    }

    private var icon: some View {
        Image(nsImage: AppArtwork.icon)
            .resizable().frame(width: 48, height: 48).accessibilityHidden(true)
    }
    private var heading: some View {
        Text("Preview").font(.system(size: 24, weight: .bold, design: .rounded))
            .lineLimit(1).fixedSize()
            .accessibilityAddTraits(.isHeader)
    }
    private var description: some View {
        Text(subtitle)
            .font(.callout).foregroundStyle(CandyTheme.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var subtitle: LocalizedStringKey {
        if model.showsAway { return "Away: calls see the avatar on the right while you are away." }
        return switch model.mode {
        case .off: model.browserOnly ? "Locked Gaze is off. Choose Browser to send the view on the right to calls."
            : "Locked Gaze is off. Choose Locked Gaze to send the view on the right to calls."
        case .passThrough: "Pass-through: calls receive the original view on the left."
        case .lockedGaze: "Calls using the Locked Gaze camera see the view on the right."
        case .away: "Away: calls see your avatar while your camera rests."
        case .browser: "Browser: meetings in your web browser that choose Locked Gaze Camera see the view on the right."
        }
    }

    /// What the right pane shows: the corrected camera or the Away avatar, made when first chosen.
    private var viewPicker: some View {
        Picker("View", selection: Binding(get: { model.showsAway }, set: { away in
            if away && !model.awayAvailable { model.makeAway() } else { model.showsAway = away }
        })) {
            Text("Locked Gaze").tag(false)
            Text("Away").tag(true)
        }
        .labelsHidden().pickerStyle(.segmented).fixedSize()
        .disabled(model.makingAway || !model.awayAvailable && model.status != .live)
        .help(model.awayAvailable ? "Show the corrected camera or your Away avatar on the right" : "Choose Away once to see it here")
    }

    private var cameraPicker: some View {
        HStack(spacing: 6) {
            Image(systemName: "video").foregroundStyle(CandyTheme.secondary).accessibilityHidden(true)
            Picker("Source Camera", selection: Binding(get: { model.selectedID }, set: { model.select($0) })) {
                Text("Automatic (System Preferred)").tag(String?.none)
                ForEach(model.cameras, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                if let id = model.selectedID, !model.cameras.contains(where: { $0.id == id }) {
                    Text("Selected Camera Unavailable").tag(Optional(id))
                }
            }
            .labelsHidden().pickerStyle(.menu).fixedSize()
        }
        .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 4)
        .background(CandyTheme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(CandyTheme.line))
        .disabled(!model.canSelect)
        .help("Source camera for the preview and the Locked Gaze camera")
    }

    private func pane(_ video: VideoLayerView, title: LocalizedStringKey, symbol: String, highlighted: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        return ZStack(alignment: .bottomLeading) {
            shape.fill(CandyTheme.surface)
            Image(systemName: symbol).font(.system(size: 34, weight: .light))
                .foregroundStyle(CandyTheme.line)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VideoSurface(view: video)
            Label(title, systemImage: symbol)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .foregroundStyle(highlighted ? CandyTheme.buttonText : CandyTheme.text)
                .background(highlighted ? CandyTheme.accent : CandyTheme.surface, in: Capsule())
                .padding(12)
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .overlay(shape.strokeBorder(highlighted ? CandyTheme.accent : CandyTheme.line, lineWidth: highlighted ? 2 : 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(highlighted ? "Locked Gaze view" : "Original camera view")
    }

    @ViewBuilder private var status: some View {
        switch model.status {
        case .live:
            EmptyView()
        case .starting:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Starting camera…")
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(CandyTheme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(CandyTheme.line))
        case .failed(let message):
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 26)).foregroundStyle(CandyTheme.accentInk).accessibilityHidden(true)
                Text("Preview unavailable").font(.system(size: 17, weight: .bold, design: .rounded))
                Text(message).font(.callout).foregroundStyle(CandyTheme.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            .padding(24).frame(maxWidth: 420)
            .background(CandyTheme.surface, in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(CandyTheme.line))
        }
    }
}

private struct VideoSurface: NSViewRepresentable {
    let view: VideoLayerView
    func makeNSView(context: Context) -> VideoLayerView { view }
    func updateNSView(_ nsView: VideoLayerView, context: Context) {}
}

/// Side-by-side live preview. Frames arrive only while the window is open and are never stored.
@MainActor
final class PreviewWindow: NSObject, NSWindowDelegate {
    let model = PreviewModel()
    private let feed: PreviewFeed
    private let original = VideoLayerView()
    private let corrected = VideoLayerView()
    private var window: NSWindow?
    private let log = Logger(subsystem: CameraContract.appID, category: "Preview")
    private(set) var isOpen = false
    /// The avatar the right pane plays when Away is chosen.
    var awayAvatar: AwayAvatar? {
        didSet {
            model.awayAvailable = awayAvatar != nil
            if awayAvatar == nil { model.showsAway = false }
            playAway()
        }
    }
    /// Makes a player for the right pane; called on that pane's queue.
    var makeAwayPlayer: (@Sendable (AwayAvatar) throws -> AwayPlayer)?
    private var awayTimer: DispatchSourceTimer?
    private var watching: AnyCancellable?
    var onOpen: () -> Void = {}
    var onClose: () -> Void = {}

    init(feed: PreviewFeed) {
        self.feed = feed
        super.init()
        feed.display = { [weak self] in self?.display($0) }
        watching = model.$showsAway.dropFirst().removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.playAway() }
        }
    }

    /// The photo an avatar is being made from stays in the right pane until the avatar moves.
    func showAway(photo: CVPixelBuffer?) {
        guard isOpen else { return }
        model.showsAway = true
        if let photo { corrected.show(photo) }
    }

    /// Plays the avatar in the right pane at 30 fps while the window is open and Away is chosen.
    private func playAway() {
        awayTimer?.cancel(); awayTimer = nil
        guard isOpen, model.showsAway, let avatar = awayAvatar, let makeAwayPlayer else {
            if isOpen && !model.showsAway { corrected.show(nil) }
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "local.lockedgaze.app.preview-away", qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: CameraContract.frameDuration.seconds, leeway: .milliseconds(2))
        var player: AwayPlayer?
        timer.setEventHandler { [weak self] in
            if player == nil { player = try? makeAwayPlayer(avatar) }
            guard let frame = try? player?.next() else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.awayTimer === timer else { return }
                    self.corrected.show(frame)
                }
            }
        }
        awayTimer = timer
        timer.resume()
    }

    func show() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 450),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.title = String(localized: "Locked Gaze Preview")
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.backgroundColor = CandyTheme.window
            window.isReleasedWhenClosed = false
            window.delegate = self
            let host = NSHostingView(rootView: PreviewView(model: model, original: original, corrected: corrected))
            host.sizingOptions = [.minSize]
            window.contentView = host
            window.setContentSize(NSSize(width: 1000, height: 450))
            window.center()
            self.window = window
        }
        if !isOpen {
            isOpen = true
            log.notice("Preview opened")
            reset()
            feed.setEnabled(true)
            playAway()
            onOpen()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Clears the panes until the next session delivers a frame.
    func reset() {
        clear()
        model.status = .starting
    }

    func fail(_ error: Error) {
        clear()
        model.status = .failed(error.localizedDescription)
        log.notice("Preview unavailable: \(error.localizedDescription, privacy: .public)")
    }

    private func clear() {
        original.show(nil)
        corrected.show(nil)
    }

    private func display(_ frame: PreviewFeed.Frame) {
        guard isOpen else { return }
        if case .failed = model.status { return }
        original.show(frame.original)
        if !model.showsAway { corrected.show(frame.corrected) }
        if model.status != .live {
            model.status = .live
            log.notice("Preview showing frames")
        }
    }

    func windowWillClose(_ notification: Notification) {
        isOpen = false
        log.notice("Preview closed")
        feed.setEnabled(false)
        awayTimer?.cancel(); awayTimer = nil
        if awayAvatar == nil { model.showsAway = false }
        clear()
        onClose()
    }
}
