import Foundation

/// How Locked Gaze holds the gaze on the camera.
enum GazeStyle: String, CaseIterable {
    /// Always straight into the camera.
    case straight
    /// Into the camera most of the time, with small human eye movements around it.
    case natural

    static let defaultsKey = "gazeStyle"
    var title: String {
        switch self {
        case .straight: String(localized: "Look Straight")
        case .natural: String(localized: "Natural Eye Movements")
        }
    }
}

/// The direction the person reads in, from their own point of view. The small horizontal
/// steps of `GazeStyle.natural` follow it, like eyes moving along a line of text.
enum WritingDirection: String, CaseIterable {
    case leftToRight, rightToLeft

    static let defaultsKey = "gazeWritingDirection"
    var title: String {
        switch self {
        case .leftToRight: String(localized: "Left to Right")
        case .rightToLeft: String(localized: "Right to Left")
        }
    }
}

/// Gaze micro-movements: offsets from the camera, in radians, for the eye decoder.
///
/// Most of the time the gaze rests on the camera. Now and then it looks just below the camera
/// for a moment, or takes a few small steps along a line of text in the writing direction and
/// comes back. Jumps are quick, like real saccades, and a slow drift keeps the eyes from
/// standing perfectly still. Every amplitude is a few degrees at most: the gaze stays locked
/// on the camera, it only stops looking frozen.
///
/// Not thread-safe: use it from one queue.
final class GazeMicroMotion {
    struct Settings: Equatable {
        /// Seconds the gaze rests on the camera between movements: at least `restMin`, on average `restMean`.
        var restMin = 0.8, restMean = 2.5
        /// Share of movements that are a look just below the camera; the rest are line steps.
        var downShare = 0.35
        /// Radians below the camera, and seconds the look is held.
        var downMin = 0.04, downMax = 0.08, downHoldMin = 0.5, downHoldMax = 1.8
        /// Radians from the centre to each end of a line, steps per line, and seconds per step.
        var lineMin = 0.03, lineMax = 0.07, lineSteps = 3, stepHoldMin = 0.3, stepHoldMax = 1.0
        /// Seconds per jump.
        var saccade = 0.06
        /// Radians of slow drift around each fixation.
        var drift = 0.006
    }

    struct Offset: Equatable { var pitch: Double; var yaw: Double }

    let settings: Settings
    let direction: WritingDirection
    private struct Key { let time: Double; let pitch: Double; let yaw: Double }
    private var keys: [Key] = []
    private var origin: Double?
    private var random: UInt64
    private let phases: [Double]

    init(direction: WritingDirection, settings: Settings = Settings(), seed: UInt64 = UInt64.random(in: 1...UInt64.max)) {
        self.settings = settings; self.direction = direction
        var state = seed
        phases = (0..<4).map { _ in Self.next(&state) * 2 * .pi }
        random = state
    }

    /// The offset at `time` (seconds on any steady clock, such as the system uptime). Times
    /// before the first call, or more than a few seconds behind the latest one, read as rest.
    func offset(at time: Double) -> Offset {
        if origin == nil { origin = time; keys = [Key(time: 0, pitch: 0, yaw: 0)] }
        let t = time - origin!
        while keys.last!.time <= t + 1 { planMovement() }
        // Keep only what a slightly late frame can still need.
        if let first = keys.firstIndex(where: { $0.time > t - 5 }), first > 1 { keys.removeFirst(first - 1) }
        var pitch = 0.0, yaw = 0.0
        if let j = keys.firstIndex(where: { $0.time > t }), j > 0 {
            let a = keys[j - 1], b = keys[j], u = (t - a.time) / max(b.time - a.time, 1e-6), s = u * u * (3 - 2 * u)
            pitch = a.pitch + (b.pitch - a.pitch) * s; yaw = a.yaw + (b.yaw - a.yaw) * s
        }
        let d = settings.drift / 2
        pitch += d * (sin(t * 0.9 + phases[0]) + sin(t * 0.37 + phases[1]))
        yaw += d * (sin(t * 0.7 + phases[2]) + sin(t * 0.29 + phases[3]))
        return Offset(pitch: pitch, yaw: yaw)
    }

    private func planMovement() {
        let s = settings
        var t = keys.last!.time
        func add(_ pitch: Double, _ yaw: Double, after seconds: Double) { t += max(seconds, 0.001); keys.append(Key(time: t, pitch: pitch, yaw: yaw)) }
        let rest = min(s.restMin - log1p(-uniform(0, 1)) * max(s.restMean - s.restMin, 0), max(s.restMean, s.restMin) * 3)
        add(0, 0, after: rest)
        if uniform(0, 1) < s.downShare {
            let pitch = -uniform(s.downMin, s.downMax), yaw = uniform(-0.015, 0.015)
            add(pitch, yaw, after: s.saccade)
            add(pitch, yaw, after: uniform(s.downHoldMin, s.downHoldMax))
        } else {
            // The decoder's yaw > 0 turns the eyes to the viewer's right, which is the person's
            // left: reading left to right goes from yaw > 0 to yaw < 0.
            let sign = direction == .leftToRight ? 1.0 : -1.0
            let half = uniform(s.lineMin, s.lineMax), pitch = -uniform(0, 0.02), steps = max(s.lineSteps, 1)
            for k in 0..<steps {
                let yaw = steps == 1 ? 0 : sign * half * (1 - 2 * Double(k) / Double(steps - 1))
                add(pitch, yaw, after: s.saccade)
                add(pitch, yaw, after: uniform(s.stepHoldMin, s.stepHoldMax))
            }
        }
        add(0, 0, after: s.saccade * 1.5)
    }

    private func uniform(_ a: Double, _ b: Double) -> Double { a + (b - a) * Self.next(&random) }
    private static func next(_ state: inout UInt64) -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
    }
}
