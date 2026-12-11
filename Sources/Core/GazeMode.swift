import Foundation

/// What Locked Gaze sends: nothing, the original camera or the corrected view through the
/// virtual camera, an avatar of the user while they step away, or the corrected view to
/// browsers only (for Macs whose device management blocks the virtual camera).
enum GazeMode: String, CaseIterable, Codable, Sendable {
    case off, passThrough, lockedGaze, away, browser

    var title: String {
        switch self {
        case .off: String(localized: "Off")
        case .passThrough: String(localized: "Pass-through")
        case .lockedGaze: String(localized: "Locked Gaze")
        case .away: String(localized: "Away")
        case .browser: String(localized: "Browser")
        }
    }
    /// Pass-through and Locked Gaze need the virtual camera. Away plays through it when it is
    /// allowed, and to browsers only on a Mac that blocks it; Off and Browser do not need it.
    var usesVirtualCamera: Bool { self == .passThrough || self == .lockedGaze }
}
