import Foundation

/// One snapshot drives the mode items, status icon, Dock badge and controls.
struct CameraPresentation {
    /// The checked mode: where the camera is or is going.
    let mode: GazeMode
    /// The mode the status icon shows; it changes only once a transition completes.
    let iconMode: GazeMode
    let status: String
    let canSwitch: Bool
    let dockBadge: String

    /// `away`: the avatar plays, in the active session or, while `browsing`, to browsers.
    /// `awayChanging`: Away is being entered or left, so the switch waits and the current mode
    /// stays checked.
    init(state: CameraLifecycle.State, correcting: Bool, browsing: Bool = false, away: Bool = false,
         awayChanging: Bool = false, closing: Bool = false) {
        let effective: CameraLifecycle.State = closing ? .stopping : state
        let running: GazeMode = correcting ? .lockedGaze : .passThrough
        canSwitch = (effective == .idle || effective == .active) && !awayChanging
        switch effective {
        case .active where away: mode = .away; iconMode = .away; status = String(localized: "Away"); dockBadge = String(localized: "Away")
        case .idle where browsing && away && !closing: mode = .away; iconMode = .away; status = String(localized: "Away"); dockBadge = String(localized: "Away")
        case .idle where browsing && !closing: mode = .browser; iconMode = .browser; status = String(localized: "Browser"); dockBadge = String(localized: "Web")
        case .idle: mode = .off; iconMode = .off; status = String(localized: "Off"); dockBadge = String(localized: "Off")
        case .starting: mode = running; iconMode = .off; status = String(localized: "Starting…"); dockBadge = "…"
        case .active: mode = running; iconMode = running; status = running.title; dockBadge = correcting ? String(localized: "On") : String(localized: "Pass")
        case .stopping: mode = .off; iconMode = .off; status = String(localized: "Stopping…"); dockBadge = "…"
        }
    }
}
