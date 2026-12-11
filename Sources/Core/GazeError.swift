import Foundation

enum GazeError: LocalizedError {
    /// A sentence for the user, already in the app's language.
    case message(String)
    /// An internal fault. `detail` is an English diagnostic for support, shown inside a localized sentence.
    case technical(String)
    var errorDescription: String? {
        switch self {
        case .message(let message): message
        case .technical(let detail): String(localized: "Locked Gaze ran into a technical problem (\(detail)). Quit Locked Gaze and open it again.")
        }
    }
}
