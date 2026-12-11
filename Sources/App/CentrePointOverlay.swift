import AppKit
import SwiftUI

/// The dot at the centre of the screen that the person looks at when Away starts.
@MainActor
final class CentrePointModel: ObservableObject {
    /// The notice is on the screen; the dot waits until it is read.
    @Published var reading = false
    /// The photo and the blink are taken: the person is free to go.
    @Published var done = false
}

/// What the photo needs, shown before the dot until the person presses Ready.
struct AwayNoticeView: View {
    let answer: (Bool) -> Void

    var body: some View {
        VStack(spacing: 18) {
            Text("Stay in view, alone, with nothing in front of your face")
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Cancel") { answer(false) }.keyboardShortcut(.cancelAction).buttonStyle(CandyButtonStyle())
                Button("Ready") { answer(true) }.keyboardShortcut(.defaultAction).buttonStyle(CandyButtonStyle(primary: true))
            }
        }
        .frame(width: 340)
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.12)))
        .environment(\.colorScheme, .dark)
    }
}

struct CentrePointView: View {
    @ObservedObject var model: CentrePointModel

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                RadialGradient(colors: [.black.opacity(0.18), .black.opacity(0.42)], center: .center,
                               startRadius: 0, endRadius: max(geometry.size.width, geometry.size.height) * 0.7)
                if !model.reading {
                    CentreDot(done: model.done)
                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    Text(model.done ? "Done. You can step away." : "Look at the dot and blink once")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 22).padding(.vertical, 12)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.12)))
                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2 + 84)
                }
            }
        }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }
}

/// A glowing dot with a soft pulse, which turns into a check mark.
private struct CentreDot: View {
    let done: Bool

    var body: some View {
        TimelineView(.animation(paused: done)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
            ZStack {
                // Pulse: a halo that grows and fades, once every 1.4 s.
                Circle().fill(CandyTheme.accent.opacity(done ? 0 : 0.45 * (1 - phase)))
                    .frame(width: 30, height: 30).scaleEffect(1 + 1.3 * phase)
                Circle().fill(RadialGradient(colors: [CandyTheme.accent.opacity(0.55), .clear], center: .center, startRadius: 4, endRadius: 34))
                    .frame(width: 68, height: 68)
                Circle().fill(.white).frame(width: 26, height: 26)
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 1)
                if done {
                    Image(systemName: "checkmark").font(.system(size: 14, weight: .bold)).foregroundStyle(CandyTheme.buttonText)
                } else {
                    Circle().fill(CandyTheme.accent).frame(width: 11, height: 11)
                }
            }
        }
        .frame(width: 96, height: 96)
    }
}

/// Shows the dot over everything on one screen, the way subtitle overlays stay on top: a
/// borderless non-activating panel above full-screen apps and on every Space, which never takes
/// focus, lets clicks through and is left out of screen sharing and screenshots.
@MainActor
final class CentrePointOverlay {
    private let model = CentrePointModel()
    private var panel: NSPanel?
    private var notice: NSPanel?
    private var answer: CheckedContinuation<Bool, Never>?

    /// Shows what the photo needs on the screen with the pointer, where Away was chosen, and waits
    /// for Ready. Returns false if the person cancels or Away ends meanwhile. Only the notice takes
    /// clicks, so the call stays within reach.
    func askToGetReady() async -> Bool {
        reply(false)
        model.reading = true
        show()
        guard let panel else { return false }
        // Under the question about sound that macOS may ask at the same time.
        panel.level = .floating
        let host = NSHostingView(rootView: AwayNoticeView { [weak self] in self?.reply($0) })
        host.setFrameSize(host.fittingSize)
        let notice = KeyPanel(contentRect: host.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        prepare(notice)
        notice.level = .floating
        notice.contentView = host
        notice.onCancel = { [weak self] in self?.reply(false) }
        notice.setFrameOrigin(NSPoint(x: panel.frame.midX - host.frame.width / 2, y: panel.frame.midY - host.frame.height / 2))
        notice.orderFrontRegardless()
        notice.makeKey()
        self.notice = notice
        return await withCheckedContinuation { answer = $0 }
    }

    /// Shows the dot in place of the notice.
    func showDot() {
        model.reading = false
        panel?.level = Self.top
    }

    private func reply(_ ready: Bool) {
        notice?.orderOut(nil); notice = nil
        let waiting = answer; answer = nil
        waiting?.resume(returning: ready)
    }

    private static let top = NSWindow.Level(Int(CGWindowLevelForKey(.overlayWindow)))

    private func prepare(_ panel: NSPanel) {
        panel.hidesOnDeactivate = false
        panel.worksWhenModal = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        // Space membership and capture exclusion are registered when the panel is first shown,
        // so both are set before that.
        panel.collectionBehavior = [.stationary, .ignoresCycle, .canJoinAllSpaces, .fullScreenAuxiliary]
        panel.sharingType = .none
    }

    private func show() {
        let mouse = NSEvent.mouseLocation
        guard panel == nil, let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens.first else { return }
        model.done = false
        let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        prepare(panel)
        panel.becomesKeyOnlyIfNeeded = true
        panel.ignoresMouseEvents = true
        panel.level = Self.top
        let host = NSHostingView(rootView: CentrePointView(model: model))
        host.wantsLayer = true
        host.layer?.backgroundColor = .clear
        panel.contentView = host
        panel.setFrame(screen.frame, display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        fade(panel, to: 1, seconds: 0.18, curve: .easeOut)
        self.panel = panel
    }

    /// Says that the person may go, then closes after a moment.
    func finish() {
        model.done = true
        let shown = panel
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            MainActor.assumeIsolated { if let self, self.panel === shown { self.close() } }
        }
    }

    func close() {
        reply(false)
        guard let panel else { return }
        self.panel = nil
        fade(panel, to: 0, seconds: 0.15, curve: .easeIn) { panel.orderOut(nil) }
    }

    private func fade(_ panel: NSPanel, to alpha: CGFloat, seconds: TimeInterval, curve: CAMediaTimingFunctionName, then: (() -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = seconds
            context.timingFunction = CAMediaTimingFunction(name: curve)
            panel.animator().alphaValue = alpha
        }, completionHandler: then)
    }
}
