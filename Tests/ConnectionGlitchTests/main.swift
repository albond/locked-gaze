import CoreVideo
import Foundation

let width = 1280, height = 720

struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

func buffer(_ width: Int = width, _ height: Int = height, _ pixel: (Int, Int) -> UInt32 = { _, _ in 0 }) -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &made)
    CVPixelBufferLockBaseAddress(made!, []); defer { CVPixelBufferUnlockBaseAddress(made!, []) }
    let base = CVPixelBufferGetBaseAddress(made!)!, stride = CVPixelBufferGetBytesPerRow(made!)
    for y in 0..<height {
        let row = (base + y * stride).assumingMemoryBound(to: UInt32.self)
        for x in 0..<width { row[x] = pixel(x, y) }
    }
    return made!
}
func pixels(_ buffer: CVPixelBuffer) -> [UInt32] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = CVPixelBufferGetBaseAddress(buffer)!, stride = CVPixelBufferGetBytesPerRow(buffer), width = CVPixelBufferGetWidth(buffer)
    return (0..<CVPixelBufferGetHeight(buffer)).flatMap { y in
        Array(UnsafeBufferPointer(start: (base + y * stride).assumingMemoryBound(to: UInt32.self), count: width))
    }
}

let grey: UInt32 = 0xFF808080, white: UInt32 = 0xFFFFFFFF
let away = buffer { _, _ in grey }, live = buffer { _, _ in white }, target = buffer()
let settings = ConnectionGlitch.Settings()
for seed in 0..<4 as Range<UInt64> {
    var random = Seeded(state: seed)
    let glitch = ConnectionGlitch(from: away, settings: settings, random: &random)!
    var frame = 0, share = 0.0, partly = 0
    while !glitch.isOver {
        precondition(glitch.next(live: live, into: target), "Every live frame gives a picture")
        let shown = pixels(target)
        precondition(shown.allSatisfy { $0 == grey || $0 == white }, "Only the old and the live picture are shown")
        let now = Double(shown.filter { $0 == white }.count) / Double(shown.count)
        precondition(now >= share, "A part that arrived stays")
        if frame < settings.frozen { precondition(now == 0, "The picture stands still first") }
        if now > 0.05 && now < 0.95 { partly += 1 }
        share = now; frame += 1
    }
    precondition(frame == settings.frozen + settings.broken + settings.rough, "The drop has a fixed length")
    precondition(share == 1, "The last picture is wholly live")
    precondition(partly >= 4, "The picture is partly frozen for a while")
}

// Arrived parts are coarse first; at the end the picture is the live one, pixel for pixel.
let detailed = buffer { x, y in 0xFF000000 | UInt32((x * 7 + y * 13) % 256) * 0x010101 }
var random = Seeded(state: 9)
let glitch = ConnectionGlitch(from: away, settings: settings, random: &random)!
for _ in 0..<(settings.frozen + settings.broken) { _ = glitch.next(live: detailed, into: target) }
precondition(pixels(target) != pixels(detailed), "The arrived picture is coarse")
let held = buffer()
precondition(glitch.hold(into: held) && pixels(held) == pixels(target), "A paused camera keeps the last picture")
while !glitch.isOver { _ = glitch.next(live: detailed, into: target) }
precondition(pixels(target) == pixels(detailed), "The last picture is sharp")

// Sizes that are no multiple of a block, and a camera of another size.
let odd = buffer(333, 211) { _, _ in grey }, oddLive = buffer(333, 211) { _, _ in white }, oddTarget = buffer(333, 211)
let small = ConnectionGlitch(from: odd, settings: settings, random: &random)!
precondition(!small.next(live: live, into: oddTarget), "Another size is refused")
while !small.isOver { precondition(small.next(live: oddLive, into: oddTarget)) }
precondition(pixels(oddTarget).allSatisfy { $0 == white }, "The edges arrive too")
print("PASS: the picture stops, breaks into parts, arrives coarse and ends live and sharp; pauses and odd sizes")
