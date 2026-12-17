import CoreVideo
import Foundation

enum PixelCopy {
    /// Copies 32BGRA rows between buffers of the same size; strides may differ. Colour attachments follow.
    static func bgra(from source: CVPixelBuffer, to target: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        guard width == CVPixelBufferGetWidth(target), height == CVPixelBufferGetHeight(target),
              CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(target) == kCVPixelFormatType_32BGRA else { return false }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(target, [])
        defer {
            CVPixelBufferUnlockBaseAddress(target, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(target) else { return false }
        let sourceStride = CVPixelBufferGetBytesPerRow(source), targetStride = CVPixelBufferGetBytesPerRow(target)
        for row in 0..<height { memcpy(to + row * targetStride, from + row * sourceStride, width * 4) }
        CVBufferPropagateAttachments(source, target)
        return true
    }

    /// Writes `from` blended toward `toward` by `weight` (0 keeps `from`, 1 gives `toward`) into
    /// `target`, all 32BGRA of one size; strides may differ. Used for the fade into Away.
    static func blendBGRA(_ from: CVPixelBuffer, toward: CVPixelBuffer, weight: Float, into target: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(target), height = CVPixelBufferGetHeight(target)
        guard [from, toward, target].allSatisfy({ CVPixelBufferGetWidth($0) == width && CVPixelBufferGetHeight($0) == height
                                                  && CVPixelBufferGetPixelFormatType($0) == kCVPixelFormatType_32BGRA }) else { return false }
        CVPixelBufferLockBaseAddress(from, .readOnly)
        CVPixelBufferLockBaseAddress(toward, .readOnly)
        CVPixelBufferLockBaseAddress(target, [])
        defer {
            CVPixelBufferUnlockBaseAddress(target, [])
            CVPixelBufferUnlockBaseAddress(toward, .readOnly)
            CVPixelBufferUnlockBaseAddress(from, .readOnly)
        }
        guard let a = CVPixelBufferGetBaseAddress(from), let b = CVPixelBufferGetBaseAddress(toward),
              let out = CVPixelBufferGetBaseAddress(target) else { return false }
        // Weights in 1/256 steps: a * keep + b * w never exceeds 255 * 256, so UInt16 holds it.
        let w = UInt16(max(0, min(256, (weight * 256).rounded()))), keep = 256 - w
        let wide = SIMD16<UInt16>(repeating: w), keepWide = SIMD16<UInt16>(repeating: keep)
        let bytes = width * 4, chunks = bytes / 16
        let strideA = CVPixelBufferGetBytesPerRow(from), strideB = CVPixelBufferGetBytesPerRow(toward)
        let strideOut = CVPixelBufferGetBytesPerRow(target)
        for row in 0..<height {
            let rowA = UnsafeRawPointer(a + row * strideA), rowB = UnsafeRawPointer(b + row * strideB), rowOut = out + row * strideOut
            for chunk in 0..<chunks {
                let offset = chunk * 16
                let pa = SIMD16<UInt16>(truncatingIfNeeded: rowA.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self))
                let pb = SIMD16<UInt16>(truncatingIfNeeded: rowB.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self))
                let mixed = (pa &* keepWide &+ pb &* wide) &>> 8
                rowOut.storeBytes(of: SIMD16<UInt8>(truncatingIfNeeded: mixed), toByteOffset: offset, as: SIMD16<UInt8>.self)
            }
            for offset in (chunks * 16)..<bytes {
                let pa = UInt16(rowA.load(fromByteOffset: offset, as: UInt8.self))
                let pb = UInt16(rowB.load(fromByteOffset: offset, as: UInt8.self))
                rowOut.storeBytes(of: UInt8(truncatingIfNeeded: (pa * keep + pb * w) >> 8), toByteOffset: offset, as: UInt8.self)
            }
        }
        CVBufferPropagateAttachments(from, target)
        return true
    }
}
