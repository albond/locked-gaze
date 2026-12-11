import Foundation

/// Follows speech by its loudness alone: whether somebody speaks now, and when a phrase ends.
/// It keeps a few numbers and no sound.
struct SpeechRhythm {
    struct Settings: Equatable {
        /// Decibels below full scale that always count as silence, and how far below the recent
        /// loudest sound a pause is.
        var floor = -52.0, range = 24.0
        /// Seconds for the recent loudest sound to fall by 10 decibels.
        var forget = 12.0
        /// Seconds of speech that make a phrase, and of quiet that end it. Shorter sounds, such as
        /// a message chime, are not speech.
        var phrase = 1.4, pause = 0.35
    }

    let settings: Settings
    /// Somebody has been speaking for at least `phrase` seconds.
    private(set) var speaking = false
    /// Phrases ended so far.
    private(set) var phrases = 0
    private var loudest = -Double.infinity, loud = 0.0, quiet = 0.0

    init(settings: Settings = Settings()) { self.settings = settings }

    /// `level` is the root mean square of `seconds` of sound, 1 at full scale.
    mutating func add(level: Double, seconds: Double) {
        guard seconds > 0, level.isFinite else { return }
        let decibels = 20 * log10(max(level, 1e-9))
        loudest = max(decibels, loudest - 10 * seconds / settings.forget)
        if decibels > max(settings.floor, loudest - settings.range) {
            loud += seconds + (loud > 0 ? quiet : 0); quiet = 0
            if loud >= settings.phrase { speaking = true }
            return
        }
        quiet += seconds
        guard quiet >= settings.pause else { return }
        if speaking { phrases += 1 }
        speaking = false; loud = 0
    }
}
