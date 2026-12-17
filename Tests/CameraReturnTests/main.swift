import Foundation

/// A camera on a clock of its own: no test waits for real time.
@MainActor
private final class FakeCamera {
    struct Missing: Error {}
    var time = 100.0, connections = 0, waits: [TimeInterval] = []
    /// The camera can be connected from this time, and is live from this connection on.
    var appears = 0.0, liveFrom = 1, liveAfter = 0.2, cancelled = false

    func run() async throws -> Bool {
        try await CameraReturn.run(now: { self.time }, sleep: { self.time += $0 }, connect: {
            if self.cancelled { throw CancellationError() }
            guard self.time >= self.appears else { throw Missing() }
            self.connections += 1
        }, isLive: { seconds in
            self.waits.append(seconds)
            let live = self.connections >= self.liveFrom && self.liveAfter <= seconds
            self.time += live ? self.liveAfter : seconds
            return live
        })
    }
}

@main
enum CameraReturnTests {
    @MainActor static func main() async throws {
        let ready = FakeCamera()
        var live = try await ready.run()
        precondition(live && ready.connections == 1 && ready.time < 101, "A ready camera comes back at once")

        let slow = FakeCamera(); slow.liveAfter = 4
        live = try await slow.run()
        precondition(live && slow.connections == 1, "A camera that needs four seconds is not connected twice")

        let late = FakeCamera(); late.appears = 103
        live = try await late.run()
        precondition(live && late.connections == 1 && late.time < 104, "A camera that appears late after sleep is found")

        let stuck = FakeCamera(); stuck.liveFrom = 2
        live = try await stuck.run()
        precondition(live && stuck.connections == 2, "A connected camera without a picture is connected anew")

        let silent = FakeCamera(); silent.liveFrom = .max
        live = try await silent.run()
        precondition(!live && silent.connections == 2 && silent.time == 110, "A silent camera ends the wait on time")

        let gone = FakeCamera(); gone.appears = .infinity
        do { _ = try await gone.run(); preconditionFailure("A missing camera must be reported") } catch is FakeCamera.Missing {}
        precondition(gone.time <= 110 && gone.waits.isEmpty, "A missing camera ends the wait on time")

        let stopped = FakeCamera(); stopped.cancelled = true
        do { _ = try await stopped.run(); preconditionFailure("A stopped session must end the wait") } catch is CancellationError {}
        precondition(stopped.time == 100, "A stopped session is not tried again")
        print("PASS: ready, slow, late, stuck, silent and missing cameras after Away; a stopped session ends at once")
    }
}
