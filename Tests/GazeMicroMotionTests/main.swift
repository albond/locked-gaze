import Foundation

// Gaze micro-movements: bounded, mostly at rest, quick jumps, mirrored by reading direction.
let step = 1.0 / 30, minutes = 10.0
func run(_ direction: WritingDirection, seed: UInt64, settings: GazeMicroMotion.Settings = .init(), start: Double = 1234.5) -> [GazeMicroMotion.Offset] {
    let motion = GazeMicroMotion(direction: direction, settings: settings, seed: seed)
    return (0..<Int(minutes * 60 / step)).map { motion.offset(at: start + Double($0) * step) }
}
let s = GazeMicroMotion.Settings()
for seed: UInt64 in [1, 7, 42, 99_999] {
    let a = run(.leftToRight, seed: seed)
    precondition(a == run(.leftToRight, seed: seed), "same seed must give the same movements")
    precondition(a.allSatisfy { $0.pitch.isFinite && $0.yaw.isFinite })
    let maxPitch = a.map { abs($0.pitch) }.max()!, maxYaw = a.map { abs($0.yaw) }.max()!
    precondition(maxPitch <= s.downMax + s.drift + 1e-9, "pitch \(maxPitch) beyond the micro range")
    precondition(maxYaw <= s.lineMax + 0.015 + s.drift + 1e-9, "yaw \(maxYaw) beyond the micro range")
    precondition(maxPitch < 0.3 && maxYaw < 0.5, "outside the decoder's usable range")
    let resting = Double(a.filter { hypot($0.pitch, $0.yaw) < 0.012 }.count) / Double(a.count)
    precondition(resting > 0.45, "gaze should rest on the camera most of the time, rested \(resting)")
    let moves = zip(a, a.dropFirst()).filter { hypot($1.pitch - $0.pitch, $1.yaw - $0.yaw) > 0.01 }.count
    precondition(moves > Int(minutes * 60 / s.restMean / 2), "too few jumps: \(moves)")
    // A jump lasts about `saccade` seconds: no frame-to-frame change larger than a full step.
    let biggest = zip(a, a.dropFirst()).map { hypot($1.pitch - $0.pitch, $1.yaw - $0.yaw) }.max()!
    precondition(biggest <= 2 * s.lineMax + 0.02, "frame-to-frame jump \(biggest) too large")
}
var still = GazeMicroMotion.Settings(); still.drift = 0; still.downShare = 0
let ltr = run(.leftToRight, seed: 5, settings: still), rtl = run(.rightToLeft, seed: 5, settings: still)
precondition(zip(ltr, rtl).allSatisfy { abs($0.yaw + $1.yaw) < 1e-12 && abs($0.pitch - $1.pitch) < 1e-12 }, "right to left must mirror left to right")
// Reading left to right starts on the person's left, which is the viewer's right (yaw > 0).
let firstStep = ltr.first { abs($0.yaw) > 0.02 }!
precondition(firstStep.yaw > 0, "left-to-right line must start at yaw > 0")
// Slightly late frames, and a long pause, stay bounded.
let motion = GazeMicroMotion(direction: .leftToRight, seed: 3)
_ = motion.offset(at: 100); _ = motion.offset(at: 110)
let late = motion.offset(at: 108), before = motion.offset(at: 50), after = motion.offset(at: 100 + 3600)
for o in [late, before, after] { precondition(abs(o.pitch) < 0.1 && abs(o.yaw) < 0.1) }
print("PASS: gaze micro-movements bounded, mostly at rest, quick jumps, mirrored by reading direction, \(Int(minutes)) min x 4 seeds")
