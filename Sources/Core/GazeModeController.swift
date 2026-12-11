/// Maps the modes onto the camera lifecycle. Off stops the camera; Pass-through
/// and Locked Gaze share one running session and switch by flipping correction only.
/// Away plays the avatar in that running session while the source camera rests; it is
/// entered from Pass-through or Locked Gaze and left the same way. From Browser it plays to
/// browsers only (the virtual camera session stays stopped) and is left back to Browser.
/// Browser keeps the virtual camera session stopped: the browser starts its own session
/// on demand while a site holds the Locked Gaze camera.
@MainActor
final class GazeModeController {
    private let lifecycle: CameraLifecycle
    private let applyCorrection: (Bool) -> Void
    private let enterAway: () async throws -> Void
    private let leaveAway: () async throws -> Void
    /// Ends Away playing to browsers at once, when it gives way to Off or a running mode.
    private let endAway: () async -> Void
    /// Correction for the running or starting session; kept while the camera is off.
    private(set) var correcting = true
    /// Browser mode: the lifecycle stays idle and browsers get corrected frames on demand.
    private(set) var browsing = false
    /// The avatar plays: in the active session, or to browsers while `browsing`.
    private(set) var away = false
    /// Away is being entered or left; other requests wait for it.
    private(set) var awayChanging = false
    var onChange: (() -> Void)?

    init(lifecycle: CameraLifecycle, enterAway: @escaping () async throws -> Void = {},
         leaveAway: @escaping () async throws -> Void = {}, endAway: @escaping () async -> Void = {},
         applyCorrection: @escaping (Bool) -> Void) {
        self.lifecycle = lifecycle
        self.enterAway = enterAway
        self.leaveAway = leaveAway
        self.endAway = endAway
        self.applyCorrection = applyCorrection
        applyCorrection(correcting)
    }

    /// The mode the camera is in or is moving to.
    var target: GazeMode {
        switch lifecycle.state {
        case .idle, .stopping: browsing ? (away ? .away : .browser) : .off
        case .starting, .active: away ? .away : correcting ? .lockedGaze : .passThrough
        }
    }

    /// Call when the lifecycle changes: a stopped or restarting session has no Away.
    func lifecycleChanged() {
        if away && !browsing && lifecycle.state != .active { away = false; onChange?() }
    }

    /// Call when Away playing to browsers stops on its own, such as with a new source camera.
    func awayEnded() {
        if away && browsing { away = false; onChange?() }
    }

    func set(_ mode: GazeMode) async throws {
        guard !awayChanging else { throw GazeError.message(String(localized: "The camera is changing state. Try again in a moment.")) }
        if mode == .away { return try await startAway() }
        if away && browsing {
            // Back to Browser fades into the live picture; any other mode ends Away at once.
            if mode == .browser {
                awayChanging = true; onChange?()
                defer { awayChanging = false; onChange?() }
                try await leaveAway()
                away = false
                return
            }
            away = false; onChange?()
            await endAway()
        }
        if away && (mode == .passThrough || mode == .lockedGaze) {
            setCorrection(mode == .lockedGaze)
            awayChanging = true; onChange?()
            defer { awayChanging = false; onChange?() }
            try await leaveAway()
            away = false
            return
        }
        // Off and Browser stop the session, and Away with it.
        if away { away = false; onChange?() }
        if mode == .browser {
            switch lifecycle.state {
            case .idle: break
            case .active: try await lifecycle.setEnabled(false)
            case .starting, .stopping: throw GazeError.message(String(localized: "The camera is changing state. Try again in a moment."))
            }
            if !browsing { browsing = true; onChange?() }
            return
        }
        if browsing { browsing = false; onChange?() }
        guard mode != .off else { return try await lifecycle.setEnabled(false) }
        guard lifecycle.state != .stopping else { throw GazeError.message(String(localized: "The camera is changing state. Try again in a moment.")) }
        setCorrection(mode == .lockedGaze)
        // A starting session picks up the new correction when its first frame arrives.
        if lifecycle.state == .idle { try await lifecycle.setEnabled(true) }
    }

    private func startAway() async throws {
        guard !away else { return }
        guard (lifecycle.state == .active && !browsing) || (lifecycle.state == .idle && browsing) else {
            throw GazeError.message(String(localized: "Away starts from Pass-through, Locked Gaze or Browser. Choose one of them first, then Away."))
        }
        awayChanging = true; onChange?()
        defer { awayChanging = false; onChange?() }
        try await enterAway()
        away = true
    }

    private func setCorrection(_ correcting: Bool) {
        guard correcting != self.correcting else { return }
        self.correcting = correcting
        applyCorrection(correcting)
        onChange?()
    }
}
