import CoreVideo
import Foundation

/// The way back from Away, drawn as a short connection drop: the picture stops, then parts of it
/// jump to the live picture, coarse at first, until all of it is live and sharp. The person rarely
/// sits exactly where the avatar did, and a drop hides that where a fade would show two heads.
/// Confined to a single queue.
final class ConnectionGlitch {
    struct Settings {
        /// Frames the whole picture stands still.
        var frozen = 8
        /// Frames in which parts of the picture arrive.
        var broken = 16
        /// Frames in which the parts turn sharp.
        var rough = 8
        /// Frames between two updates of the arrived parts.
        var gap = 2...5
        /// Blocks, from left to right and on to the next row, that arrive together.
        var run = 6...26
        /// Side of a block and of the coarse cells in it, in pixels.
        var block = 40
        var cell = 10
    }

    private struct Block { let x: Int, y: Int, arrives: Int, sharpens: Int }
    private let settings: Settings
    private let canvas: CVPixelBuffer
    private let blocks: [Block]
    private let updates: Set<Int>
    private var frame = 0

    /// Starts from `picture`, the last one of Away. Nil when there is no memory for a copy.
    init?(from picture: CVPixelBuffer, settings: Settings = Settings(), random: inout some RandomNumberGenerator) {
        let width = CVPixelBufferGetWidth(picture), height = CVPixelBufferGetHeight(picture)
        var made: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &made) == kCVReturnSuccess,
              let made, PixelCopy.bgra(from: picture, to: made) else { return nil }
        canvas = made
        self.settings = settings
        let arrived = settings.frozen + settings.broken
        var times = [settings.frozen]
        while let last = times.last, case let next = last + Int.random(in: settings.gap, using: &random), next < arrived { times.append(next) }
        updates = Set(times)
        var blocks: [Block] = [], left = 0, arrives = 0, sharpens = 0
        for y in stride(from: 0, to: height, by: settings.block) {
            for x in stride(from: 0, to: width, by: settings.block) {
                if left == 0 {
                    left = Int.random(in: settings.run, using: &random)
                    arrives = times.randomElement(using: &random)!
                    sharpens = arrived + Int.random(in: 0..<max(1, settings.rough), using: &random)
                }
                left -= 1
                blocks.append(Block(x: x, y: y, arrives: arrives, sharpens: sharpens))
            }
        }
        self.blocks = blocks
    }

    /// The next picture is wholly live.
    var isOver: Bool { frame >= settings.frozen + settings.broken + settings.rough }

    /// Draws the next picture from the `live` one.
    func next(live: CVPixelBuffer, into target: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetWidth(live) == CVPixelBufferGetWidth(canvas), CVPixelBufferGetHeight(live) == CVPixelBufferGetHeight(canvas),
              CVPixelBufferGetPixelFormatType(live) == kCVPixelFormatType_32BGRA else { return false }
        update(from: live)
        frame += 1
        return hold(into: target)
    }

    /// The last picture again, for a camera that pauses.
    func hold(into target: CVPixelBuffer) -> Bool { PixelCopy.bgra(from: canvas, to: target) }

    private func update(from live: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(live, .readOnly)
        CVPixelBufferLockBaseAddress(canvas, [])
        defer {
            CVPixelBufferUnlockBaseAddress(canvas, [])
            CVPixelBufferUnlockBaseAddress(live, .readOnly)
        }
        guard let from = CVPixelBufferGetBaseAddress(live), let to = CVPixelBufferGetBaseAddress(canvas) else { return }
        let width = CVPixelBufferGetWidth(canvas), height = CVPixelBufferGetHeight(canvas)
        let fromStride = CVPixelBufferGetBytesPerRow(live), toStride = CVPixelBufferGetBytesPerRow(canvas)
        for block in blocks {
            let right = min(block.x + settings.block, width), bottom = min(block.y + settings.block, height)
            if frame >= block.sharpens {
                for y in block.y..<bottom { memcpy(to + y * toStride + block.x * 4, from + y * fromStride + block.x * 4, (right - block.x) * 4) }
            } else if updates.contains(frame), frame >= block.arrives {
                for y in stride(from: block.y, to: bottom, by: settings.cell) {
                    for x in stride(from: block.x, to: right, by: settings.cell) {
                        let rows = y..<min(y + settings.cell, bottom), columns = x..<min(x + settings.cell, right)
                        var sum = SIMD4<UInt32>()
                        for row in rows {
                            let pixels = (from + row * fromStride).assumingMemoryBound(to: SIMD4<UInt8>.self)
                            for column in columns { sum &+= SIMD4<UInt32>(truncatingIfNeeded: pixels[column]) }
                        }
                        let mean = SIMD4<UInt8>(truncatingIfNeeded: sum / UInt32(rows.count * columns.count))
                        for row in rows {
                            let pixels = (to + row * toStride).assumingMemoryBound(to: SIMD4<UInt8>.self)
                            for column in columns { pixels[column] = mean }
                        }
                    }
                }
            }
        }
    }
}
