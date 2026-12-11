import Foundation

/// Finds two frames while the person looks at the centre of the screen and blinks once: a calm
/// one with open eyes, which becomes the Away avatar, and the one with the eyes most closed,
/// which its blinks are drawn from. It sees only face points; the caller keeps the pictures.
struct AwayMomentPicker {
    struct Settings: Equatable {
        /// Seconds of a steady face before a photo is taken or a blink counts.
        var settle = 1.0
        /// Seconds to wait for a photo and a blink.
        var timeout = 12.0
        /// Eye distances per second the face may move and still count as steady.
        var steadySpeed = 1.2
        /// Shares of the usual eye opening: open enough for the photo, a blink begins, the eyes
        /// are shut, and the blink is over (some people open them fully only a second later).
        var open = 0.92, closing = 0.6, shut = 0.4, reopened = 0.5
        /// A longer closure is not a blink: the eyes rest or look down.
        var longestBlink = 0.8
        /// Mouth opening over its width that counts as closed lips; more makes a photo worse.
        var closedLips = 0.06
        /// A photo older than this gives way to a newer one that is about as good.
        var freshness = 1.0
    }
    enum Keep: Equatable { case nothing, photo, closedEyes }
    enum Failure: Equatable { case noFace, noBlink }
    enum State: Equatable { case looking, done, failed(Failure) }

    let settings: Settings
    private(set) var state = State.looking
    private var started: Double?
    private var last: (time: Double, centre: SIMD2<Double>)?
    private var steadySince: Double?
    private var speed = 0.0
    private var openings: [Double] = []
    private var photo: (time: Double, cost: Double)?
    private var blink: (since: Double, opening: Double)?
    private var sawFace = false
    /// The eyes stayed closed for too long; a blink counts again once they open.
    private var resting = false

    init(settings: Settings = Settings()) { self.settings = settings }

    /// `points`: the frame's 68 face points, or nil without a face. Says whether to keep this
    /// frame, replacing the one kept before for the same purpose.
    mutating func add(time: Double, points: [SIMD2<Double>]?) -> Keep {
        guard state == .looking else { return .nothing }
        let start = started ?? time
        started = start
        if time - start > settings.timeout {
            state = .failed(sawFace ? .noBlink : .noFace)
            return .nothing
        }
        guard let points, points.count == 68, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            last = nil; steadySince = nil; blink = nil
            return .nothing
        }
        let eyes = Self.distance(Self.mean(points[36..<42]), Self.mean(points[42..<48]))
        guard eyes > 1 else { return .nothing }
        sawFace = true
        // The nose and the jaw: a blink does not move them.
        let centre = (Self.mean(points[27..<36]) + Self.mean(points[0..<17])) / 2
        if let last, time > last.time {
            speed += 0.4 * (Self.distance(centre, last.centre) / eyes / (time - last.time) - speed)
        } else { speed = 0 }
        last = (time, centre)
        // The lids pull the other face points along a little, so a blink is not cut short by speed.
        guard speed < settings.steadySpeed || blink != nil else { steadySince = nil; return .nothing }
        let since = steadySince ?? time
        steadySince = since

        let opening = Self.eyeOpening(points)
        openings.append(opening)
        guard time - since >= settings.settle else { return .nothing }
        // The usual opening: most frames are not blinks.
        let usual = openings.sorted()[openings.count * 3 / 4]
        guard usual > 0 else { return .nothing }
        let share = opening / usual

        if let current = blink {
            if time - current.since > settings.longestBlink { blink = nil; resting = true; return .nothing }
            if share >= settings.reopened {
                if current.opening <= settings.shut * usual { state = .done } else { blink = nil }
                return .nothing
            }
            if opening < current.opening { blink!.opening = opening; return .closedEyes }
            return .nothing
        }
        if share >= settings.reopened { resting = false }
        if share <= settings.closing {
            // Without a photo yet, this blink only shows that the person is here.
            guard photo != nil, !resting else { return .nothing }
            blink = (time, opening)
            return .closedEyes
        }
        guard share >= settings.open else { return .nothing }
        let cost = speed + 4 * max(0, Self.mouthOpening(points) - settings.closedLips)
        if let photo, cost >= photo.cost, !(time - photo.time > settings.freshness && cost < photo.cost * 1.3 + 0.02) { return .nothing }
        photo = (time, cost)
        return .photo
    }

    /// Height over width of both eyes.
    static func eyeOpening(_ p: [SIMD2<Double>]) -> Double {
        [36, 42].reduce(0) { sum, b in
            sum + (distance(p[b + 1], p[b + 5]) + distance(p[b + 2], p[b + 4])) / max(2 * distance(p[b], p[b + 3]), 1e-6)
        } / 2
    }
    /// Gap between the lips over the mouth's inner width.
    static func mouthOpening(_ p: [SIMD2<Double>]) -> Double { distance(p[62], p[66]) / max(distance(p[60], p[64]), 1e-6) }
    private static func mean(_ p: ArraySlice<SIMD2<Double>>) -> SIMD2<Double> { p.reduce(SIMD2(0, 0), +) / Double(p.count) }
    private static func distance(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { (((a - b) * (a - b)).sum()).squareRoot() }
}
