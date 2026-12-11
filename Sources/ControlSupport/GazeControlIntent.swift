import AppIntents
import AppKit
import WidgetKit
import OSLog

// Shared between host and WidgetKit extension. Only the host changes camera state.
enum GazeControlState {
    /// A fixed kind, so controls already added to Control Center keep working.
    static let kind = "local.lockedgaze.app.eye-contact"
    static let passThroughKind = "local.lockedgaze.app.mode.pass-through"
    static let offKind = "local.lockedgaze.app.mode.off"
    static let browserKind = "local.lockedgaze.app.mode.browser"
    static let awayKind = "local.lockedgaze.app.mode.away"
    static let widgetKind = "local.lockedgaze.app.mode-widget"
    static let panelKind = "local.lockedgaze.app.mode-panel"
    private static var store: ControlStateStore? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "LGAppGroup") as? String,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        return ControlStateStore(url: container.appendingPathComponent("camera-control-state.json"))
    }
    /// Off unless the publishing host process is still running.
    static var mode: GazeMode {
        store?.mode { pid in
            NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "local.lockedgaze.app"
        } ?? .off
    }
    /// Device management blocks the virtual camera, so Pass-through and Locked Gaze cannot run.
    static var virtualCameraBlocked: Bool { store?.virtualCameraBlocked ?? false }
    /// True once a host since 1.0.1 has launched on this Mac; read it before the first publish.
    static var hasPublishedState: Bool {
        store.map { FileManager.default.fileExists(atPath: $0.url.path) } ?? false
    }
    @MainActor static var setMode: ((GazeMode) async throws -> Void)?
    @MainActor static var showPanel: (() -> Void)?
    @MainActor static func publish(_ mode: GazeMode, virtualCameraBlocked: Bool = false) {
        do {
            guard let store else { throw CocoaError(.fileNoSuchFile) }
            try store.publish(mode: mode, processID: ProcessInfo.processInfo.processIdentifier, virtualCameraBlocked: virtualCameraBlocked)
        } catch {
            Logger(subsystem: "local.lockedgaze.app", category: "ControlState").error("Cannot publish camera control state: \(error.localizedDescription, privacy: .public)")
        }
        reload()
    }
    static func reload() {
        if #available(macOS 26.0, *) { ControlCenter.shared.reloadAllControls() }
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }
    /// Turning a mode on selects it; turning the current one off switches Locked Gaze off.
    @MainActor static func select(_ mode: GazeMode, on: Bool) async throws {
        guard let setMode else { throw ControlError.hostUnavailable }
        try await setMode(on ? mode : .off)
    }
    enum ControlError: LocalizedError {
        case hostUnavailable
        var errorDescription: String? { String(localized: "Open Locked Gaze and try again.") }
    }
}

enum GazeModeOption: String, AppEnum {
    case off, passThrough, lockedGaze, away, browser
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Mode"
    static var caseDisplayRepresentations: [GazeModeOption: DisplayRepresentation] = [
        .off: "Off", .passThrough: "Pass-through", .lockedGaze: "Locked Gaze", .away: "Away", .browser: "Browser"
    ]
    init(_ mode: GazeMode) { self = GazeModeOption(rawValue: mode.rawValue) ?? .off }
    var mode: GazeMode { GazeMode(rawValue: rawValue) ?? .off }
}

/// Desktop widget buttons. The host app owns the camera, so the intent runs there.
struct SelectGazeModeIntent: AppIntent {
    static var title: LocalizedStringResource = "Choose Locked Gaze Mode"
    static var description = IntentDescription("Switch Locked Gaze off, to pass-through, to eye contact correction, to your Away avatar, or to eye contact correction for web browsers only.")
    static var openAppWhenRun = true
    @Parameter(title: "Mode") var mode: GazeModeOption

    init() {}
    init(mode: GazeMode) { self.mode = GazeModeOption(mode) }

    @MainActor func perform() async throws -> some IntentResult {
        try await GazeControlState.select(mode.mode, on: true)
        return .result()
    }
}

// Control Center toggles. Each carries only its Bool value, as Control Center requires.
@available(macOS 26.0, *)
struct SetLockedGazeIntent: SetValueIntent {
    static var title: LocalizedStringResource = "Set Locked Gaze"
    static var description = IntentDescription("Turn eye contact correction on, or switch Locked Gaze off.")
    static var supportedModes: IntentModes { .foreground }
    @Parameter(title: "Locked Gaze") var value: Bool
    @MainActor func perform() async throws -> some IntentResult {
        try await GazeControlState.select(.lockedGaze, on: value)
        return .result()
    }
}

@available(macOS 26.0, *)
struct SetPassThroughIntent: SetValueIntent {
    static var title: LocalizedStringResource = "Set Pass-through"
    static var description = IntentDescription("Send the original camera through Locked Gaze, or switch Locked Gaze off.")
    static var supportedModes: IntentModes { .foreground }
    @Parameter(title: "Pass-through") var value: Bool
    @MainActor func perform() async throws -> some IntentResult {
        try await GazeControlState.select(.passThrough, on: value)
        return .result()
    }
}

@available(macOS 26.0, *)
struct SetGazeOffIntent: SetValueIntent {
    static var title: LocalizedStringResource = "Switch Locked Gaze Off"
    static var description = IntentDescription("Stop the Locked Gaze camera.")
    static var supportedModes: IntentModes { .foreground }
    @Parameter(title: "Off") var value: Bool
    @MainActor func perform() async throws -> some IntentResult {
        try await GazeControlState.select(.off, on: value)
        return .result()
    }
}

@available(macOS 26.0, *)
struct SetAwayIntent: SetValueIntent {
    static var title: LocalizedStringResource = "Set Away"
    static var description = IntentDescription("Show your Away avatar while you are away, or switch Locked Gaze off.")
    static var supportedModes: IntentModes { .foreground }
    @Parameter(title: "Away") var value: Bool
    @MainActor func perform() async throws -> some IntentResult {
        try await GazeControlState.select(.away, on: value)
        return .result()
    }
}

@available(macOS 26.0, *)
struct SetBrowserIntent: SetValueIntent {
    static var title: LocalizedStringResource = "Set Browser"
    static var description = IntentDescription("Correct eye contact for meetings in your web browser only, or switch Locked Gaze off.")
    static var supportedModes: IntentModes { .foreground }
    @Parameter(title: "Browser") var value: Bool
    @MainActor func perform() async throws -> some IntentResult {
        try await GazeControlState.select(.browser, on: value)
        return .result()
    }
}

/// The Control Center button. Control Center has no multi-position control, so the host
/// shows its own panel with the mode switch and source cameras.
@available(macOS 26.0, *)
struct ShowModePanelIntent: AppIntent {
    static var title: LocalizedStringResource = "Show Locked Gaze Mode and Camera"
    static var description = IntentDescription("Open a panel to switch the Locked Gaze mode and choose the source camera.")
    static var supportedModes: IntentModes { .foreground }
    @MainActor func perform() async throws -> some IntentResult {
        guard let showPanel = GazeControlState.showPanel else { throw GazeControlState.ControlError.hostUnavailable }
        showPanel()
        return .result()
    }
}
