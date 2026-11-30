import Foundation

/// One AutoMix transition, worked out before the blend begins.
struct AutoMixPlan: Equatable {
    let outgoingId: String
    let incomingId: String
    /// The incoming player's rate: the outgoing tempo over the incoming one. Pitch is kept
    /// by the player's spectral time-pitch algorithm.
    let rate: Float
    /// Seconds in one bar of the outgoing song, at its own tempo.
    let barLength: TimeInterval
    /// How long the songs overlap, from `startTime` to the outgoing song's end.
    let blendLength: TimeInterval
    /// Seconds into the outgoing song at which the blend starts: a bar boundary.
    let startTime: TimeInterval
}

/// Decides whether two songs can be blended like a DJ, from the BPM the server reads out of
/// the files. Pure: the player supplies the songs and the clock, and does the audio.
///
/// There is no beat-grid analysis here. The grid is assumed to begin at the song's first
/// beat, which is true of most produced music and wrong for a track that opens on a pickup.
/// That is why the tempo gate is tight and why a plain crossfade is still a good
/// transition — a blend at the wrong tempo never is.
enum AutoMixPlanner {
    /// A blend starts at the last bar line that leaves about this much of the song to play
    /// it, and runs to the end: between the bounds below.
    private static let targetBlend: TimeInterval = 8
    private static let minimumBlend: TimeInterval = 6
    private static let maximumBlend: TimeInterval = 12
    /// How far a song may be stretched before the blend sounds wobbly. A DJ would rather
    /// cut than pitch a record this far.
    private static let maximumTempoRatio: Double = 0.08
    private static let beatsPerBar: Double = 4
    /// Genres whose timing is part of the performance, or where there is no beat to match:
    /// these get the crossfade instead.
    private static let noMixGenres = ["classical", "live", "spoken", "audiobook", "podcast", "comedy", "sermon"]

    /// The blend between these two songs, or nil when a crossfade should carry the change.
    static func plan(
        outgoing: Song,
        incoming: Song,
        duration: TimeInterval,
        currentTime: TimeInterval,
        isPitchAdjusted: Bool = false,
        repeatMode: RepeatMode = .off,
        sleepTimerEndOfSong: Bool = false
    ) -> AutoMixPlan? {
        guard duration.isFinite, duration > 0, currentTime < duration,
              !outgoing.isPreview, !incoming.isPreview,
              !isPitchAdjusted, repeatMode != .one, !sleepTimerEndOfSong,
              isMixable(outgoing), isMixable(incoming),
              let outgoingBPM = normalizedBPM(outgoing.bpm),
              let incomingBPM = normalizedBPM(incoming.bpm),
              let rate = matchedRate(outgoing: outgoingBPM, incoming: incomingBPM)
        else { return nil }

        let bar = beatsPerBar * 60 / outgoingBPM
        guard bar.isFinite, bar > 0 else { return nil }

        // Start at the last bar line that still leaves the target blend: the outgoing's tail
        // after it is what fades out, so it never cuts into the song.
        let start = ((duration - targetBlend) / bar).rounded(.down) * bar
        let blend = duration - start
        // The song must have played longer than the blend runs: an interlude is not something
        // to DJ into the next song halfway through.
        guard start > currentTime, start >= 2, start > blend,
              blend >= minimumBlend, blend <= maximumBlend else { return nil }

        return AutoMixPlan(
            outgoingId: outgoing.id,
            incomingId: incoming.id,
            rate: Float(rate),
            barLength: bar,
            blendLength: blend,
            startTime: start
        )
    }

    /// BPM as the beat a DJ would count. Tags are sometimes half or double the felt tempo —
    /// 85 for a 170 BPM drum & bass tune — so they are folded into one octave before the
    /// two songs are compared.
    private static func normalizedBPM(_ bpm: Int?) -> Double? {
        guard let bpm, bpm > 0 else { return nil }
        var value = Double(bpm)
        while value < 70 { value *= 2 }
        while value > 180 { value /= 2 }
        return value
    }

    /// The rate that lines the incoming song up with the outgoing one, or nil when they are
    /// too far apart. A tag can be an octave out, so both readings of the same tempo are
    /// tried before giving up: 85 against 170 is a match at 1×, not a half-speed blend.
    private static func matchedRate(outgoing: Double, incoming: Double) -> Double? {
        var best: Double?
        for octave in [-1.0, 0.0, 1.0] {
            let rate = outgoing / incoming * pow(2, octave)
            guard abs(rate - 1) <= maximumTempoRatio else { continue }
            if best == nil || abs(rate - 1) < abs(best! - 1) { best = rate }
        }
        return best
    }

    private static func isMixable(_ song: Song) -> Bool {
        guard let genre = song.genre?.lowercased(), !genre.isEmpty else { return true }
        return !noMixGenres.contains { genre.contains($0) }
    }
}
