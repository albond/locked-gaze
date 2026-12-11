import AppKit
import SwiftUI

/// What the Settings window shows and changes. The app delegate owns the stored values and
/// applies a change; the window only reports it.
@MainActor
final class SettingsModel: ObservableObject {
    enum Tab: CaseIterable {
        case settings, about
        var title: String {
            switch self {
            case .settings: String(localized: "Settings")
            case .about: String(localized: "About")
            }
        }
    }
    @Published var tab = Tab.settings
    @Published var gazeStyle = GazeStyle.straight
    @Published var writingDirection = WritingDirection.leftToRight
    @Published var browserEnabled = false
    /// The virtual camera is blocked here: Browser stays available whatever the switch says.
    @Published var browserRequired = false
    var setGazeStyle: (GazeStyle) -> Void = { _ in }
    var setWritingDirection: (WritingDirection) -> Void = { _ in }
    var setBrowserEnabled: (Bool) -> Void = { _ in }
}

struct SettingsView: View {
    /// One size for both tabs: the window never jumps when switching, and new settings scroll.
    static let size = CGSize(width: 480, height: 660)
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            tabs.padding(.top, 18).padding(.bottom, 4)
            switch model.tab {
            case .settings:
                ScrollView { settings }.scrollIndicators(.automatic)
            case .about:
                ScrollView { AboutView(compact: true) }.scrollBounceBehavior(.basedOnSize)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
        .foregroundStyle(CandyTheme.text).tint(CandyTheme.accentInk)
        .background(CandyBackground())
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(SettingsModel.Tab.allCases, id: \.self) { tab in
                Button { model.tab = tab } label: {
                    Text(tab.title)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 18).padding(.vertical, 7)
                        .foregroundStyle(model.tab == tab ? CandyTheme.buttonText : CandyTheme.secondary)
                        .background(model.tab == tab ? CandyTheme.accent : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.tab == tab ? .isSelected : [])
            }
        }
        .padding(4)
        .background(CandyTheme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(CandyTheme.line))
    }

    private var settings: some View {
        VStack(spacing: 16) {
            card(title: "Eye Movements", symbol: "eye") {
                VStack(spacing: 8) {
                    choice(GazeStyle.straight.title, detail: "Your gaze stays exactly on the camera.",
                           selected: model.gazeStyle == .straight) { model.setGazeStyle(.straight) }
                    choice(GazeStyle.natural.title,
                           detail: "Your gaze stays on the camera, but now and then moves a little, as people's eyes do: just below the camera, or along a line of text, then back.",
                           selected: model.gazeStyle == .natural) { model.setGazeStyle(.natural) }
                }
                divider
                // Side by side, or one under the other where the words are too long for one row.
                ViewThatFits(in: .horizontal) {
                    HStack { readingTitle; Spacer(); readingPicker }
                    VStack(alignment: .leading, spacing: 8) { readingTitle; readingPicker }
                }
                .disabled(model.gazeStyle != .natural)
                .opacity(model.gazeStyle == .natural ? 1 : 0.45)
            }
            card(title: "Browser Mode", symbol: "globe") {
                Toggle(isOn: Binding(get: { model.browserEnabled || model.browserRequired }, set: { model.setBrowserEnabled($0) })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Show Browser mode").font(.callout.weight(.medium))
                        Text(model.browserRequired
                             ? "Always on here: your Mac's management blocks the Locked Gaze camera, so meetings in Safari or Chrome are the way to use Locked Gaze."
                             : "Use Locked Gaze in meetings in Safari or Chrome, without the Locked Gaze camera. Adds Browser to the menu and the Mode and Camera panel.")
                            .font(.caption).foregroundStyle(CandyTheme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch).tint(CandyTheme.accent)
                .disabled(model.browserRequired)
            }
            Label("Changes apply right away, also during a call.", systemImage: "checkmark.circle")
                .font(.caption).foregroundStyle(CandyTheme.secondary)
                .padding(.top, 2)
        }
        .padding(.horizontal, 32).padding(.top, 14).padding(.bottom, 28)
    }

    private var readingTitle: some View { Text("Reading direction").font(.callout.weight(.medium)) }
    private var readingPicker: some View {
        Picker("Reading direction", selection: Binding(get: { model.writingDirection }, set: { model.setWritingDirection($0) })) {
            ForEach(WritingDirection.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .labelsHidden().pickerStyle(.segmented).fixedSize()
    }

    private var divider: some View { Rectangle().fill(CandyTheme.line).frame(height: 1).accessibilityHidden(true) }

    private func card<Content: View>(title: LocalizedStringKey, symbol: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: symbol).font(.headline)
            content()
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(CandyTheme.surface, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(CandyTheme.line))
    }

    private func choice(_ title: String, detail: LocalizedStringKey, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18)).foregroundStyle(selected ? CandyTheme.accentInk : CandyTheme.line)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.callout.weight(.semibold))
                    Text(detail).font(.caption).foregroundStyle(CandyTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(selected ? CandyTheme.blush : .clear, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? CandyTheme.accent : CandyTheme.line))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor
final class SettingsWindow {
    let model = SettingsModel()
    private var window: NSWindow?
    func show(tab: SettingsModel.Tab = .settings) {
        model.tab = tab
        let window = self.window ?? makeWindow()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    /// The window, sized to its content and centred, not yet on screen.
    func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(localized: "Locked Gaze Settings")
        window.titlebarAppearsTransparent = true
        window.backgroundColor = CandyTheme.window
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView(model: model))
        window.centerOnActiveScreen()
        return window
    }
}
