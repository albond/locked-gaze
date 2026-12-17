import Foundation

/// Brings the source camera back after Away. After sleep a camera can appear late or connect
/// without sending a picture, so each try connects it anew until the picture is live or the time is up.
@MainActor
enum CameraReturn {
    struct Settings {
        /// Seconds for all tries together.
        var deadline: TimeInterval = 10
        /// Seconds a connected camera has to bring the live picture back before it is connected anew.
        var patience: TimeInterval = 5
        /// Seconds between tries when the camera cannot be connected.
        var pause: TimeInterval = 0.5
    }

    /// `connect` starts the camera; `isLive` waits up to the given seconds for the live picture.
    /// Returns false when a connected camera stayed silent, throws when it could not be connected.
    static func run(_ settings: Settings = Settings(),
                    now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                    sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1e9)) },
                    connect: () async throws -> Void, isLive: (TimeInterval) async -> Bool) async throws -> Bool {
        let end = now() + settings.deadline
        while true {
            do {
                try await connect()
                if await isLive(max(0, min(settings.patience, end - now()))) { return true }
                if now() >= end { return false }
            } catch {
                if error is CancellationError || now() + settings.pause >= end { throw error }
                try await sleep(settings.pause)
            }
        }
    }
}
