import Foundation

@MainActor final class Latch {
    var continuation: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
@main struct GazeModeTests {
    @MainActor static func main() async throws {
        var events: [String] = []
        var correction: [Bool] = []
        let lifecycle = CameraLifecycle(prepare: {}, start: { events.append("start") }, stop: { events.append("stop") })
        let modes = GazeModeController(lifecycle: lifecycle) { correction.append($0) }
        precondition(modes.target == .off && correction == [true])

        // Off -> Pass-through starts the camera without correction.
        try await modes.set(.passThrough)
        precondition(events == ["start"] && lifecycle.state == .active && modes.target == .passThrough && correction.last == false)
        // Pass-through <-> Locked Gaze flips correction only: no restart, no stop.
        for _ in 0..<20 {
            try await modes.set(.lockedGaze); precondition(modes.target == .lockedGaze && correction.last == true)
            try await modes.set(.passThrough); precondition(modes.target == .passThrough && correction.last == false)
        }
        precondition(events == ["start"], "Switching between running modes must not restart the camera")
        let flips = correction.count
        try await modes.set(.passThrough); precondition(correction.count == flips, "Re-selecting the mode is a no-op")
        // Locked Gaze -> Off and Off -> Locked Gaze skip the middle mode.
        try await modes.set(.lockedGaze); try await modes.set(.off)
        precondition(events == ["start", "stop"] && modes.target == .off)
        try await modes.set(.lockedGaze)
        precondition(events == ["start", "stop", "start"] && modes.target == .lockedGaze && correction.last == true)
        try await modes.set(.off); try await modes.set(.off)
        precondition(events.last == "stop" && events.count == 4 && lifecycle.state == .idle)
        // The last running mode is kept while off, but Off still reads as Off.
        try await modes.set(.passThrough); try await modes.set(.off)
        precondition(modes.target == .off && !modes.correcting)
        print("PASS: Off, Pass-through and Locked Gaze in every order; running modes switch without a restart")

        // Browser keeps the virtual camera session stopped; leaving it for a running mode starts it.
        events.removeAll()
        try await modes.set(.lockedGaze)
        try await modes.set(.browser)
        precondition(events == ["start", "stop"] && lifecycle.state == .idle && modes.target == .browser && modes.browsing)
        try await modes.set(.browser); precondition(events.count == 2, "Re-selecting Browser is a no-op")
        try await modes.set(.passThrough)
        precondition(events == ["start", "stop", "start"] && modes.target == .passThrough && !modes.browsing)
        try await modes.set(.browser); try await modes.set(.off)
        precondition(modes.target == .off && !modes.browsing && lifecycle.state == .idle && events.count == 4)
        try await modes.set(.browser); try await modes.set(.lockedGaze)
        precondition(modes.target == .lockedGaze && correction.last == true && lifecycle.state == .active)
        try await modes.set(.off)
        print("PASS: Browser stops the virtual camera session and hands over to every other mode")

        // While the camera is starting, a running mode only changes correction for that start.
        let gate = Latch(); var starts = 0
        let slow = CameraLifecycle(prepare: { await gate.wait() }, start: { starts += 1 }, stop: {})
        var slowCorrection: [Bool] = []
        let slowModes = GazeModeController(lifecycle: slow) { slowCorrection.append($0) }
        var changes = 0
        slowModes.onChange = { changes += 1 }
        let starting = Task { try await slowModes.set(.lockedGaze) }
        while gate.continuation == nil { await Task.yield() }
        try await slowModes.set(.passThrough)
        precondition(slowModes.target == .passThrough && slowCorrection.last == false && changes == 1)
        gate.release(); try await starting.value
        precondition(starts == 1 && slow.state == .active && slowModes.target == .passThrough)
        // While stopping, a running mode is refused and correction stays unchanged.
        let stopGate = Latch()
        let stopping = CameraLifecycle(prepare: {}, start: {}, stop: { await stopGate.wait() })
        let stoppingModes = GazeModeController(lifecycle: stopping) { _ in }
        try await stoppingModes.set(.lockedGaze)
        let stop = Task { try await stoppingModes.set(.off) }
        while stopGate.continuation == nil { await Task.yield() }
        do { try await stoppingModes.set(.passThrough); preconditionFailure("Accepted a mode while stopping") } catch {}
        do { try await stoppingModes.set(.browser); preconditionFailure("Accepted Browser while stopping") } catch {}
        precondition(!stoppingModes.browsing)
        precondition(stoppingModes.correcting)
        stopGate.release(); try await stop.value
        precondition(stopping.state == .idle)
        print("PASS: mode change during start applies to that start; during stop it is refused")

        // Away plays in the running session: entered and left without a camera restart.
        var awayEvents: [String] = []
        var failEnter = false
        let awayLifecycle = CameraLifecycle(prepare: {}, start: { awayEvents.append("start") }, stop: { awayEvents.append("stop") })
        var awayCorrection: [Bool] = []
        let awayModes = GazeModeController(lifecycle: awayLifecycle, enterAway: {
            if failEnter { throw GazeError.message("enter failed") }
            awayEvents.append("enter")
        }, leaveAway: { awayEvents.append("leave") }, endAway: { awayEvents.append("end") }) { awayCorrection.append($0) }
        do { try await awayModes.set(.away); preconditionFailure("Away started from Off") } catch {}
        precondition(awayEvents.isEmpty && awayModes.target == .off)
        try await awayModes.set(.passThrough)
        try await awayModes.set(.away)
        precondition(awayEvents == ["start", "enter"] && awayModes.target == .away && awayModes.away && !awayModes.awayChanging)
        try await awayModes.set(.away); precondition(awayEvents.count == 2, "Re-selecting Away is a no-op")
        try await awayModes.set(.lockedGaze)
        precondition(awayEvents == ["start", "enter", "leave"] && awayModes.target == .lockedGaze && awayCorrection.last == true)
        try await awayModes.set(.away); try await awayModes.set(.passThrough)
        precondition(awayEvents.suffix(2) == ["enter", "leave"] && awayModes.target == .passThrough && awayCorrection.last == false)
        precondition(!awayEvents.contains("stop"), "Away must not restart the camera")
        try await awayModes.set(.away); try await awayModes.set(.off)
        precondition(awayEvents.last == "stop" && !awayModes.away && awayModes.target == .off)
        try await awayModes.set(.lockedGaze); try await awayModes.set(.away); try await awayModes.set(.browser)
        precondition(awayEvents.last == "stop" && awayModes.target == .browser && !awayModes.away)
        print("PASS: Away from Pass-through and Locked Gaze only; back by either without a restart; Off and Browser stop it")

        // From Browser, Away plays to browsers only: the virtual camera session never starts.
        awayEvents.removeAll()
        try await awayModes.set(.browser)
        try await awayModes.set(.away)
        precondition(awayEvents == ["enter"] && awayModes.target == .away && awayModes.away && awayModes.browsing && awayLifecycle.state == .idle)
        try await awayModes.set(.away); precondition(awayEvents == ["enter"], "Re-selecting Away is a no-op")
        try await awayModes.set(.browser)
        precondition(awayEvents == ["enter", "leave"] && awayModes.target == .browser && !awayModes.away && awayModes.browsing)
        try await awayModes.set(.away); try await awayModes.set(.off)
        precondition(awayEvents == ["enter", "leave", "enter", "end"] && awayModes.target == .off && !awayModes.away && !awayModes.browsing)
        try await awayModes.set(.browser); try await awayModes.set(.away); try await awayModes.set(.lockedGaze)
        precondition(awayEvents.suffix(3) == ["enter", "end", "start"] && awayModes.target == .lockedGaze && !awayModes.browsing && awayLifecycle.state == .active)
        // A lifecycle change does not end Away playing to browsers.
        try await awayModes.set(.browser); try await awayModes.set(.away)
        awayModes.lifecycleChanged(); precondition(awayModes.away && awayModes.target == .away)
        awayModes.awayEnded(); precondition(!awayModes.away && awayModes.target == .browser && awayModes.browsing)
        try await awayModes.set(.away)
        try await awayModes.set(.off)
        print("PASS: Away from Browser plays to browsers only; Browser fades back, Off and running modes end it")

        // A failed start keeps the running mode; a request during the change is refused.
        try await awayModes.set(.passThrough)
        failEnter = true
        do { try await awayModes.set(.away); preconditionFailure("Away started despite a failure") } catch {}
        precondition(awayModes.target == .passThrough && !awayModes.away && !awayModes.awayChanging)
        failEnter = false
        let enterGate = Latch()
        let gated = CameraLifecycle(prepare: {}, start: {}, stop: {})
        let gatedModes = GazeModeController(lifecycle: gated, enterAway: { await enterGate.wait() }) { _ in }
        try await gatedModes.set(.lockedGaze)
        let entering = Task { try await gatedModes.set(.away) }
        while enterGate.continuation == nil { await Task.yield() }
        precondition(gatedModes.awayChanging && gatedModes.target == .lockedGaze)
        do { try await gatedModes.set(.off); preconditionFailure("Accepted Off while Away was starting") } catch {}
        enterGate.release(); try await entering.value
        precondition(gatedModes.target == .away)
        // A restart, such as a new source camera, ends Away.
        gated.onChange = { gatedModes.lifecycleChanged() }
        try await gated.restart()
        precondition(!gatedModes.away && gatedModes.target == .lockedGaze)
        print("PASS: Away failures, requests during the change and restarts")
    }
}
