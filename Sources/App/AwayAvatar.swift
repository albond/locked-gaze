import Accelerate
import CoreImage
import CoreVideo
import Foundation
import OSLog
import Vision

// Away mode: the person looks at the centre of the screen and blinks once. One frame of
// that becomes an avatar that breathes, sways, blinks, now and then tilts its head, and nods a
// little while somebody speaks in the call.
// Everything stays in memory and is gone when the app quits.

enum AwayError: LocalizedError {
    case technical(Int32)
    var errorDescription: String? {
        switch self { case .technical(let code): String(localized: "The Away avatar could not be created or shown (error \(code)).") }
    }
}

/// How Away looks and moves.
struct AwaySettings {
    var picker = AwayMomentPicker.Settings()
    var motion = AvatarMotion.Settings()
    var blinks = AvatarBlinks.Settings()
    /// What counts as speech in the sound of the call; the avatar nods to it.
    var speech = SpeechRhythm.Settings()
    /// The eyes of somebody who follows the speaker: they stay on the camera, with only a slight
    /// drift and small steps, such as from one eye of a face to the other. No reading, no glances.
    var gaze = GazeMicroMotion.Settings(restMin: 1.2, restMean: 3.5, downShare: 0.3, downMin: 0.008, downMax: 0.02, downHoldMin: 0.4, downHoldMax: 1.2,
                                        lineMin: 0.006, lineMax: 0.015, lineSteps: 2, stepHoldMin: 0.4, stepHoldMax: 1.5, drift: 0.005)
    /// Lash band above the drawn lid and the softening of its edge, in eye-patch pixels.
    var blinkLash: Float = 2
    var blinkFeather: Float = 1.5
    /// Frames of the fade from the live picture into Away.
    var fadeFrames = 12
    /// The way back to the live picture.
    var glitch = ConnectionGlitch.Settings()
}

/// The two frames Away is made from, with their 68 face points (136 floats each).
struct AwayMoment: @unchecked Sendable {
    let photo: CVPixelBuffer, photoPoints: Data
    let closed: CVPixelBuffer, closedPoints: Data
}

/// Collects the moment from live frames. Confined to the processing queue.
final class AwayMomentCapture {
    private var picker: AwayMomentPicker
    private var photo: (CVPixelBuffer, Data)?, closed: (CVPixelBuffer, Data)?
    private let reply: ReplyOnce<Result<AwayMoment, Error>>

    init(settings: AwayMomentPicker.Settings, completion: @escaping (Result<AwayMoment, Error>) -> Void) {
        picker = AwayMomentPicker(settings: settings)
        reply = ReplyOnce(completion)
    }

    /// `points` are the frame's face points, nil without a face. Returns false once it is over.
    func add(_ frame: CVPixelBuffer, points: Data?, at time: TimeInterval) -> Bool {
        let face = points.map { data in
            data.withUnsafeBytes { raw in
                let f = raw.bindMemory(to: Float.self)
                return (0..<f.count / 2).map { SIMD2(Double(f[2 * $0]), Double(f[2 * $0 + 1])) }
            }
        }
        switch picker.add(time: time, points: face) {
        case .nothing: break
        case .photo: if let points, let copy = copy(frame) { photo = (copy, points) }
        case .closedEyes: if let points, let copy = copy(frame) { closed = (copy, points) }
        }
        switch picker.state {
        case .looking: return true
        case .done:
            if let photo, let closed {
                reply.finish(.success(AwayMoment(photo: photo.0, photoPoints: photo.1, closed: closed.0, closedPoints: closed.1)))
            } else { reply.finish(.failure(AwayError.technical(-2))) }
        case .failed(.noFace):
            reply.finish(.failure(GazeError.message(String(localized: "Locked Gaze could not see your face. Sit in front of the camera and choose Away again."))))
        case .failed(.noBlink):
            reply.finish(.failure(GazeError.message(String(localized: "Locked Gaze did not see you blink. Choose Away again, look at the dot and blink once."))))
        }
        return false
    }

    func cancel(_ error: Error) { reply.finish(.failure(error)) }

    private func copy(_ frame: CVPixelBuffer) -> CVPixelBuffer? {
        guard let made = try? AwayAvatar.makeBuffer(CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame)),
              PixelCopy.bgra(from: frame, to: made) else { return nil }
        return made
    }
}

/// The avatar made from a moment. It never changes, so several players may share it.
final class AwayAvatar: @unchecked Sendable {
    let moment: AwayMoment
    fileprivate let engine: LGOneFrameAvatar

    private init(moment: AwayMoment, engine: LGOneFrameAvatar) { self.moment = moment; self.engine = engine }

    /// Takes a moment: call it away from the main thread. `store` holds the avatar models.
    static func build(from moment: AwayMoment, store: ModelStore) throws -> AwayAvatar {
        let width = CVPixelBufferGetWidth(moment.photo) / 2, height = CVPixelBufferGetHeight(moment.photo) / 2
        let mask = try personMask(moment.photo, width: width, height: height)
        let subject = subjectMask(moment.photo)
        let engine = try LGOneFrameAvatar(photo: moment.photo, points: moment.photoPoints, mask: mask,
                                          maskWidth: width, maskHeight: height,
                                          subject: subject?.data, subjectWidth: subject?.width ?? 0, subjectHeight: subject?.height ?? 0,
                                          models: store)
        Logger(subsystem: CameraContract.appID, category: "Away").notice("Avatar built from the \(engine.usesSubject ? "subject cut-out" : "person mask", privacy: .public)")
        return AwayAvatar(moment: moment, engine: engine)
    }

    /// Vision's person mask, scaled to `width` × `height`.
    static func personMask(_ frame: CVPixelBuffer, width: Int, height: Int) throws -> Data {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try VNImageRequestHandler(cvPixelBuffer: frame, orientation: .up).perform([request])
        guard let mask = request.results?.first?.pixelBuffer else { throw AwayError.technical(-8) }
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { throw AwayError.technical(-8) }
        var out = Data(count: width * height)
        let status = out.withUnsafeMutableBytes { target -> vImage_Error in
            var src = vImage_Buffer(data: base, height: vImagePixelCount(CVPixelBufferGetHeight(mask)),
                                    width: vImagePixelCount(CVPixelBufferGetWidth(mask)), rowBytes: CVPixelBufferGetBytesPerRow(mask))
            var dst = vImage_Buffer(data: target.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
            return vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
        }
        guard status == kvImageNoError else { throw AwayError.technical(-8) }
        return out
    }

    /// Vision's cut-out of the main subject at the size of the photo. It keeps headphones, microphones
    /// and hats, which the person mask loses. Nil when Vision finds no subject or fails: the avatar is
    /// then made with the person mask alone.
    static func subjectMask(_ frame: CVPixelBuffer) -> (data: Data, width: Int, height: Int)? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        // Vision reads the photo as a CIImage, so the cut-out keeps whole regions.
        let handler = VNImageRequestHandler(ciImage: CIImage(cvPixelBuffer: frame), orientation: .up)
        do {
            try handler.perform([request])
            guard let found = request.results?.first, !found.allInstances.isEmpty else { return nil }
            let mask = try found.generateScaledMaskForImage(forInstances: found.allInstances, from: handler)
            guard CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent32Float else { return nil }
            CVPixelBufferLockBaseAddress(mask, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(mask) else { return nil }
            let width = CVPixelBufferGetWidth(mask), height = CVPixelBufferGetHeight(mask)
            var out = Data(count: width * height)
            let status = out.withUnsafeMutableBytes { target -> vImage_Error in
                var src = vImage_Buffer(data: base, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: CVPixelBufferGetBytesPerRow(mask))
                var dst = vImage_Buffer(data: target.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                return vImageConvert_PlanarFtoPlanar8(&src, &dst, 1, 0, vImage_Flags(kvImageNoFlags))
            }
            return status == kvImageNoError ? (out, width, height) : nil
        } catch {
            Logger(subsystem: CameraContract.appID, category: "Away").notice("No subject cut-out: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    static func makeBuffer(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                                         kCVPixelBufferMetalCompatibilityKey as String: true]
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &made) == kCVReturnSuccess,
              let made else { throw AwayError.technical(-2) }
        return made
    }
}

/// Draws Away, one picture per 1/30 s. Until the avatar is ready it shows the photo, already with
/// the eyes on the camera, small eye movements and blinks; then the photo starts to move, with no
/// jump, because the avatar's first pose is that photo. Confined to a single queue.
final class AwayPlayer {
    private let moment: AwayMoment
    private let settings: AwaySettings
    private let gaze: LGFramePipeline, eyes: LGFramePipeline
    private let eyeMotion: GazeMicroMotion
    private let motion: AvatarMotion
    private let hearing: () -> AvatarMotion.Hearing
    private var blinks: AvatarBlinks
    private let pool: CVPixelBufferPool
    private var renderer: LGOneFrameRenderer?
    private var frame = 0
    private static let frameSeconds = CameraContract.frameDuration.seconds

    /// `models` are the live gaze models, used only on the player's queue. The avatar nods to
    /// the speech in `hearing`.
    init(moment: AwayMoment, models: LGModelProvider, direction: WritingDirection, settings: AwaySettings,
         hearing: @escaping () -> AvatarMotion.Hearing = { .init() }, avatar: AwayAvatar? = nil) throws {
        self.moment = moment; self.settings = settings; self.hearing = hearing
        gaze = LGFramePipeline(models: models)
        eyes = LGFramePipeline(models: models)
        eyes.eyeInputsOnly = true
        eyes.blinkLash = settings.blinkLash; eyes.blinkFeather = settings.blinkFeather
        guard eyes.rememberClosedEyes(of: moment.closed, points: moment.closedPoints) else { throw AwayError.technical(-5) }
        eyeMotion = GazeMicroMotion(direction: direction, settings: settings.gaze)
        motion = AvatarMotion(settings: settings.motion)
        blinks = AvatarBlinks(settings: settings.blinks, fps: 1 / Self.frameSeconds)
        let width = CVPixelBufferGetWidth(moment.photo), height = CVPixelBufferGetHeight(moment.photo)
        let attributes: [String: Any] = [kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true]
        var made: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &made) == kCVReturnSuccess, let made else { throw AwayError.technical(-2) }
        pool = made
        if let avatar { try begin(avatar) }
    }

    /// The avatar of the same moment is ready: the photo begins to move.
    func begin(_ avatar: AwayAvatar) throws { renderer = try LGOneFrameRenderer(avatar: avatar.engine) }

    func next() throws -> CVPixelBuffer {
        let time = Double(frame) * Self.frameSeconds
        frame += 1
        var shown = moment.photo, moving = false
        if let renderer {
            let pose = motion.advance(by: Self.frameSeconds, hearing: hearing()), picture = try buffer()
            moving = motion.startedMove
            guard renderer.renderPose(LGAvatarPose(roll: Float(pose.roll), yaw: Float(pose.yaw), pitch: Float(pose.pitch),
                                                   lift: Float(pose.lift), breath: Float(pose.breath)), into: picture) else { throw AwayError.technical(-7) }
            shown = picture
        }
        if let blink = blinks.next(moving: moving) {
            if blink.isFirst { eyes.reset() }
            let drawn = try buffer()
            try? eyes.processPixelBuffer(shown, into: drawn)
            if eyes.lastEyeAspect >= 0,
               eyes.drawBlink(at: blink.closure, closure: min(1, blink.closure / settings.blinks.peak), lift: blink.lift, weight: blink.weight, into: drawn) {
                shown = drawn
            }
        }
        let offset = eyeMotion.offset(at: time)
        gaze.setGazeOffsetPitch(Float(offset.pitch), yaw: Float(offset.yaw))
        let out = try buffer()
        if (try? gaze.processPixelBuffer(shown, into: out)) == nil {
            guard PixelCopy.bgra(from: shown, to: out) else { throw AwayError.technical(-3) }
        }
        return out
    }

    private func buffer() throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let made else { throw AwayError.technical(-2) }
        return made
    }
}
