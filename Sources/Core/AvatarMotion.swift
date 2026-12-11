import Foundation

/// How the Away avatar behaves: like a person who sits and follows what is said in the call. It
/// breathes and sways all the time, now and then settles into another tilt of the head and stays
/// there, and while somebody speaks it nods along a little. Sizes, speeds and pauses are drawn
/// anew for every movement, and every avatar gets its own pace, so nothing repeats.
///
/// Each part is a closed formula of time that starts where the last one ended, so nothing jumps or
/// drifts away. The first pose is the photo itself. Not thread-safe: use it from one queue.
final class AvatarMotion {
    struct Settings: Equatable {
        /// Multiplies every movement; 0 keeps the photo still.
        var gain = 1.0
        /// Seconds the picture stays the photo before the first breath.
        var start = 0.4
        /// How much avatars differ from each other in pace and size.
        var personSpread = 0.12

        // Breathing.
        /// Seconds per breath (14 a minute), the spread of their lengths and the limits.
        var breath = 4.335, breathSpread = 0.24, breathLimits = 2.8...6.5
        /// Share of a breath spent inhaling.
        var inhale = 0.39, inhaleSpread = 0.05, inhaleLimits = 0.30...0.50
        /// How early the chest falls while exhaling: 2 is even, larger is earlier.
        var exhaleShape = 5.0
        /// Size of a breath (1 is a normal one), spread and limits.
        var depth = 1.0, depthSpread = 0.25, depthLimits = 0.55...1.45
        /// Likeness of neighbouring breaths, 0...1.
        var breathMemory = 0.32
        /// Degrees the chin rises at the top of a breath of size 1.
        var breathPitch = 0.30
        /// Average seconds between sighs (9 to 10 an hour), their size and how much longer they take.
        var sighGap = 380.0, sighDepth = 1.8, sighLength = 1.5

        // The sway that never stops.
        /// Its standard deviation in degrees, its share per axis, how quickly it turns (radians
        /// per second) and how long it remembers (seconds).
        var sway = 0.32, swayRoll = 1.0, swayYaw = 0.7, swayPitch = 0.8
        var swayCorner = 8.0, swayMemory = 0.6
        /// Calmer and livelier stretches: how much the sway grows and shrinks, over how many seconds.
        var moodSpread = 0.30, moodSeconds = 15.0

        // Posture: the head settles into a tilt and stays there.
        /// Seconds a posture is held: the median, the spread and the limits.
        var hold = 50.0, holdSpread = 0.65, holdLimits = 10.0...200.0
        /// Degrees of a tilt, spread and limits.
        var tilt = 1.8, tiltSpread = 0.35, tiltLimits = 0.8...2.8
        /// Seconds of a tilt, spread and limits.
        var tiltSeconds = 1.3, tiltPaceSpread = 0.35, tiltSecondsLimits = 0.7...3.0
        /// After a tilt the head eases back by this share over these seconds.
        var tiltEase = 0.2, tiltEaseSeconds = 1.8
        /// While tilted, the chance that the next posture is about upright, and how far from
        /// upright it may end, in degrees.
        var tiltBack = 0.55, uprightSpread = 0.3
        /// Degrees the chin moves along with a tilt, either way.
        var tiltChin = 0.35

        // Nods, only while somebody speaks: a listener's small "yes, yes, yes".
        /// Average seconds between nods while somebody speaks.
        var nodGap = 7.0
        /// Attention comes and goes: how much it changes how often the avatar nods, and over how many seconds.
        var interestSpread = 0.6, interestSeconds = 20.0
        /// The chance of a nod when a phrase ends, and the seconds until it begins.
        var nodAfterPhrase = 0.40, nodDelay = 0.1...0.6
        /// Seconds from the end of one nod to the earliest next one.
        var nodRest = 1.5
        /// Degrees the chin goes down, spread and limits.
        var nod = 2.4, nodSpread = 0.35, nodLimits = 1.0...4.2
        /// Seconds of one down and up, spread and limits (about 1.2 to 2.8 a second).
        var nodSeconds = 0.50, nodPaceSpread = 0.22, nodSecondsLimits = 0.36...0.85
        /// Chances of one, two, three and four dips in a row; each is smaller than the one before.
        var nodCounts = [0.20, 0.33, 0.32, 0.15], nodFade = 0.75
        /// The chance that the chin first rises a little, and by which share of the dip.
        var nodLead = 0.45, nodLeadSize = 0.35
        /// Eye distances the head sinks per degree of chin down.
        var nodLift = 0.0025
        /// Degrees per second no movement exceeds; a large one takes longer.
        var topSpeed = 22.0
    }

    /// Measured from the photo. Radians: `roll` > 0 moves the top of the head to the right of the
    /// picture, `yaw` > 0 turns the face there, `pitch` > 0 lowers the chin. `lift` is in eye
    /// distances; `breath` is 0 exhaled and about 1 inhaled.
    struct Pose: Equatable { var roll = 0.0, yaw = 0.0, pitch = 0.0, lift = 0.0, breath = 0.0 }

    /// What the avatar hears: whether somebody speaks, and how many phrases have ended so far.
    struct Hearing: Equatable { var speaking = false, phrases = 0 }

    /// A curve through points, resting for a moment at each.
    private struct Path {
        var times: [Double], values: [Double]
        static let zero = Path(times: [0], values: [0])
        func value(at time: Double) -> Double {
            guard let next = times.firstIndex(where: { $0 > time }) else { return values.last! }
            guard next > 0 else { return values[0] }
            let t = (time - times[next - 1]) / (times[next] - times[next - 1])
            return values[next - 1] + (values[next] - values[next - 1]) * AvatarMotion.ease(t)
        }
        var end: Double { times.last! }
    }

    let settings: Settings
    /// A posture change or a nod began with the latest pose. People often blink then.
    private(set) var startedMove = false
    private var time = 0.0
    // Each part draws from its own stream, so one does not shift another.
    private var breathRandom: AvatarRandom, tiltRandom: AvatarRandom, nodRandom: AvatarRandom
    private let breathPace: Double, depthPace: Double, holdPace: Double, nodPace: Double
    private var breathStart: Double, inhaleSeconds = 0.0, exhaleSeconds = 0.0, breathSize = 0.0
    private var breathing = false, lengthMemory = 0.0, sizeMemory = 0.0
    private var tilt = Path.zero, tiltChin = Path.zero, nextTilt: Double
    private var nod = Path.zero, nextNod = Double.infinity, phrases = 0
    private var sways: [AvatarSway], mood: AvatarSway, interest: AvatarSway

    init(settings: Settings = Settings(), seed: UInt64 = .random(in: .min ... .max)) {
        self.settings = settings
        breathRandom = AvatarRandom(seed: seed)
        tiltRandom = AvatarRandom(seed: seed ^ 0x9E37_79B9_7F4A_7C15)
        nodRandom = AvatarRandom(seed: seed ^ 0xC2B2_AE3D_27D4_EB4F)
        var person = AvatarRandom(seed: seed ^ 0x1656_67B1_9E37_79F9)
        func pace() -> Double { exp((settings.personSpread * person.normal()).clamped(to: -0.3...0.3)) }
        breathPace = pace(); depthPace = pace(); holdPace = pace(); nodPace = pace()
        sways = (1...3).map { AvatarSway(corner: settings.swayCorner, memory: settings.swayMemory, seed: seed &+ $0 &* 0xD1B5_4A32_D192_ED03) }
        mood = AvatarSway(corner: 1, memory: settings.moodSeconds, seed: seed &+ 4 &* 0xD1B5_4A32_D192_ED03)
        interest = AvatarSway(corner: 1, memory: settings.interestSeconds, seed: seed &+ 5 &* 0xD1B5_4A32_D192_ED03)
        breathStart = settings.start
        nextTilt = settings.start
        nextTilt += hold() * 0.6
    }

    /// The pose `seconds` after the previous one.
    func advance(by seconds: Double, hearing: Hearing = Hearing()) -> Pose {
        let passed = max(0, seconds)
        time += passed
        startedMove = false
        while time >= breathStart + inhaleSeconds + exhaleSeconds { beginBreath(at: breathStart + inhaleSeconds + exhaleSeconds) }
        while time >= nextTilt { beginTilt(at: nextTilt) }
        listen(hearing, passed)

        let s = settings
        var breath = 0.0
        if breathing {
            let t = time - breathStart
            breath = breathSize * (t < inhaleSeconds ? Self.ease(t / inhaleSeconds) : 1 - Self.ease((t - inhaleSeconds) / exhaleSeconds, s.exhaleShape))
        }
        let roll = tilt.value(at: time), dip = nod.value(at: time)
        // The sway waits with the first breath, so Away starts from the photo.
        var sway = [0.0, 0.0, 0.0]
        let moving = min(passed, time - s.start)
        if moving > 0 {
            let size = s.sway * exp((s.moodSpread * mood.advance(by: moving)).clamped(to: -0.7...0.7))
            for axis in sways.indices { sway[axis] = size * sways[axis].advance(by: moving) }
        }
        let scale = s.gain * .pi / 180
        return Pose(roll: scale * (roll + sway[0] * s.swayRoll), yaw: scale * (sway[1] * s.swayYaw),
                    pitch: scale * (sway[2] * s.swayPitch + tiltChin.value(at: time) + dip - s.breathPitch * breath),
                    lift: -s.gain * s.nodLift * dip, breath: s.gain * breath)
    }

    private func beginBreath(at start: Double) {
        let s = settings, fresh = (1 - s.breathMemory * s.breathMemory).squareRoot()
        let length = breathRandom.normal(), size = breathRandom.normal(), share = breathRandom.normal()
        let sigh = breathing && breathRandom.next() < s.breath / max(s.sighGap, s.breath)
        lengthMemory = breathing ? s.breathMemory * lengthMemory + fresh * length : length
        sizeMemory = breathing ? s.breathMemory * sizeMemory + fresh * size : size
        var seconds = (s.breath * breathPace * exp(s.breathSpread * lengthMemory)).clamped(to: s.breathLimits)
        let inhale = (s.inhale + s.inhaleSpread * share).clamped(to: s.inhaleLimits)
        breathSize = s.depth * (depthPace * exp(s.depthSpread * sizeMemory)).clamped(to: s.depthLimits)
        if sigh { seconds = s.breath * s.sighLength; breathSize = s.depth * s.sighDepth }
        breathStart = start
        inhaleSeconds = seconds * inhale; exhaleSeconds = seconds * (1 - inhale)
        breathing = true
    }

    /// From the posture held now into another one, held until the next.
    private func beginTilt(at start: Double) {
        let s = settings, from = tilt.values.last!, chin = tiltChin.values.last!
        let tilted = abs(from) > s.tiltLimits.lowerBound / 2
        var target: Double, ease = 0.0
        if tilted, tiltRandom.next() < s.tiltBack {
            target = s.uprightSpread * tiltRandom.normal().clamped(to: -2...2)
        } else {
            let side: Double = tilted ? (from > 0 ? -1 : 1) : (tiltRandom.next() < 0.5 ? -1 : 1)
            let size = (s.tilt * exp(s.tiltSpread * tiltRandom.normal())).clamped(to: s.tiltLimits)
            target = side * size * (1 - s.tiltEase); ease = side * size * s.tiltEase
        }
        if s.tilt == 0 { target = 0; ease = 0 }
        let wanted = (s.tiltSeconds * exp(s.tiltPaceSpread * tiltRandom.normal())).clamped(to: s.tiltSecondsLimits)
        let seconds = long(wanted, target + ease - from), settled = start + seconds + s.tiltEaseSeconds
        tilt = Path(times: [start, start + seconds, settled], values: [from, target + ease, target])
        tiltChin = Path(times: [start, settled], values: [chin, s.tilt == 0 ? 0 : s.tiltChin * tiltRandom.normal().clamped(to: -1.5...1.5)])
        nextTilt = settled + hold()
        startedMove = true
    }

    /// Nods accompany speech and answer the end of a phrase.
    private func listen(_ hearing: Hearing, _ passed: Double) {
        let s = settings
        let ended = hearing.phrases != phrases
        phrases = hearing.phrases
        if time >= nextNod { beginNod(at: nextNod); nextNod = .infinity }
        let eager = nodPace * exp((s.interestSpread * interest.advance(by: passed)).clamped(to: -1.2...1.2))
        guard nextNod == .infinity, time > s.start, time >= nod.end + s.nodRest else { return }
        if ended, nodRandom.next() < s.nodAfterPhrase * eager {
            nextNod = time + nodRandom.uniform(s.nodDelay)
        } else if hearing.speaking, nodRandom.next() < passed * eager / s.nodGap {
            nextNod = time
        }
    }

    private func beginNod(at start: Double) {
        let s = settings
        let draw = nodRandom.next() * s.nodCounts.reduce(0, +)
        var count = 1, sum = s.nodCounts.first ?? 1
        while count < s.nodCounts.count, draw >= sum { sum += s.nodCounts[count]; count += 1 }
        var size = (s.nod * exp(s.nodSpread * nodRandom.normal())).clamped(to: s.nodLimits)
        let cycle = (s.nodSeconds * exp(s.nodPaceSpread * nodRandom.normal())).clamped(to: s.nodSecondsLimits)
        var path = Path(times: [start], values: [0])
        func go(to value: Double, in seconds: Double) {
            path.times.append(path.end + long(seconds, value - path.values.last!)); path.values.append(value)
        }
        if s.nod == 0 { size = 0 }
        if nodRandom.next() < s.nodLead { go(to: -size * s.nodLeadSize, in: cycle * 0.5) }
        for index in 0..<count {
            go(to: size, in: cycle * nodRandom.uniform(0.42...0.52))
            // Between dips the chin comes most of the way back; after the last it settles slowly.
            if index + 1 < count { go(to: size * nodRandom.uniform(-0.1...0.25), in: cycle * nodRandom.uniform(0.48...0.6)) }
            size *= s.nodFade * nodRandom.uniform(0.8...1.2)
        }
        go(to: 0, in: cycle * nodRandom.uniform(0.8...1.5))
        nod = path
        startedMove = true
    }

    private func hold() -> Double {
        (settings.hold * holdPace * exp(settings.holdSpread * tiltRandom.normal())).clamped(to: settings.holdLimits)
    }
    /// Long enough for `degrees` to stay under `topSpeed`: such a curve peaks at 1.875 times its mean speed.
    private func long(_ seconds: Double, _ degrees: Double) -> Double { max(seconds, 1.875 * abs(degrees) / settings.topSpeed) }

    /// 0 to 1 with no speed and no acceleration at either end. Shape 2 is the minimum-jerk curve;
    /// larger shapes are fastest earlier.
    static func ease(_ progress: Double, _ shape: Double = 2) -> Double {
        let q = progress.clamped(to: 0...1), n = shape + 1
        return 1 - pow(1 - q, n) * (1 + n * q + n * (n + 1) / 2 * q * q)
    }
}

/// Blinks at human intervals, frame by frame: how far the lids are closed, if a blink is under way.
struct AvatarBlinks {
    struct Settings: Equatable {
        /// Closure at the peak; above 1 the decoder is driven past the closed donor frame.
        var peak = 1.3
        var closeMs = 70.0, holdMs = 30.0, openTau = 45.0
        /// Each blink's pace is scaled by a random factor in this range.
        var pace = 0.85...1.25
        /// Seconds between blinks: the median, the spread and the limits. The gaps are log-normal,
        /// as in people: many short ones and now and then a long one, about 17 blinks a minute.
        var gap = 3.0, gapSpread = 0.55, gapLimits = 0.9...12.0
        /// How much avatars differ from each other in how often they blink.
        var personSpread = 0.15
        /// The chance of a second blink right after one, and the seconds between them.
        var double = 0.05, doubleGap = 0.35...0.6
        /// The chance that a movement of the head brings a blink with it, if the last is this old.
        var withMove = 0.5, withMoveAfter = 1.2
        /// The lower lid rises by this share of its distance to the eye's corner line.
        var lift = 0.25...0.40
        /// The last opening frames fade back to the open eyes over this many frames.
        var fadeOut = 2.0
    }
    struct Step: Equatable {
        /// 0 open … `peak`.
        var closure: Double
        var lift: Double
        /// How much of the drawn blink shows; the last opening frames fade into the open eyes.
        var weight: Double
        var isFirst: Bool
    }

    let settings: Settings
    let fps: Double
    private var random: AvatarRandom
    private let person: Double
    private var wait = 0, since = 0
    private var curve: [Double] = []
    private var position = 0, lift = 0.0

    init(settings: Settings = Settings(), fps: Double, seed: UInt64 = .random(in: .min ... .max)) {
        self.settings = settings; self.fps = fps
        random = AvatarRandom(seed: seed)
        person = exp((settings.personSpread * random.normal()).clamped(to: -0.35...0.35))
        wait = frames(gap())
    }

    /// The next frame's blink step; nil while the eyes are open. `moving`: the head starts to move.
    mutating func next(moving: Bool = false) -> Step? {
        if position == curve.count {
            since += 1
            if moving, Double(since) / fps >= settings.withMoveAfter, random.next() < settings.withMove { wait = min(wait, 2) }
            if wait > 0 { wait -= 1; return nil }
            curve = newCurve(); position = 0; since = 0
            lift = random.uniform(settings.lift)
            wait = frames(random.next() < settings.double ? random.uniform(settings.doubleGap) : gap())
        }
        defer { position += 1 }
        return Step(closure: curve[position], lift: lift,
                    weight: min(1, Double(curve.count - position) / max(settings.fadeOut, 1e-9)), isFirst: position == 0)
    }

    /// Open eyes between two blinks, in seconds.
    private mutating func gap() -> Double {
        (settings.gap * person * exp(settings.gapSpread * random.normal())).clamped(to: settings.gapLimits)
    }
    private func frames(_ seconds: Double) -> Int { max(1, Int((seconds * fps).rounded())) }

    private mutating func newCurve() -> [Double] {
        let s = settings, frame = 1000 / fps, pace = random.uniform(s.pace)
        let close = max(1, Int((s.closeMs * pace / frame).rounded())), hold = max(0, Int((s.holdMs * pace / frame).rounded()))
        var curve = (1...close).map { s.peak * pow(Double($0) / Double(close), 1.5) } + Array(repeating: s.peak, count: hold)
        var t = frame
        while exp(-t / (s.openTau * pace)) > 0.04 { curve.append(s.peak * exp(-t / (s.openTau * pace))); t += frame }
        return curve
    }
}

/// A slow random signal of unit standard deviation that starts at 0: white noise through three
/// low-pass filters, one with `memory` seconds and two that turn at `corner` radians per second.
struct AvatarSway {
    private static let step = 1.0 / 240
    private let slow: Double, fast: Double, scale: Double
    private var a = 0.0, b = 0.0, c = 0.0, left = 0.0
    private var random: AvatarRandom

    init(corner: Double, memory: Double, seed: UInt64) {
        slow = 1 / memory; fast = corner
        // The variance of white noise after the three filters, in closed form.
        let a2 = slow + 2 * fast, a1 = 2 * slow * fast + fast * fast, a0 = slow * fast * fast
        scale = (2 * a0 * (a1 * a2 - a0) / a2).squareRoot()
        random = AvatarRandom(seed: seed)
    }

    mutating func advance(by seconds: Double) -> Double {
        left += seconds
        while left >= Self.step / 2 {
            left -= Self.step
            a += -slow * a * Self.step + random.normal() * Self.step.squareRoot()
            b += (a - fast * b) * Self.step
            c += (b - fast * c) * Self.step
        }
        return c * scale
    }
}

struct AvatarRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    /// 0 ..< 1 (SplitMix64).
    mutating func next() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }
    mutating func uniform(_ range: ClosedRange<Double>) -> Double { range.lowerBound + (range.upperBound - range.lowerBound) * next() }
    mutating func exponential() -> Double { -log1p(-next()) }
    mutating func normal() -> Double { (2 * exponential()).squareRoot() * cos(2 * .pi * next()) }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double { min(max(self, range.lowerBound), range.upperBound) }
}
