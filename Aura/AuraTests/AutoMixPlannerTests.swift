import Testing
import Foundation
@testable import Aura

/// When two songs can be blended, and where the blend starts: the tempo gate, the bar
/// the blend lands on, and every case that should quietly fall back to a crossfade.
@Suite("AutoMix planner")
struct AutoMixPlannerTests {

    // MARK: Fixtures

    private func song(
        id: String = "outgoing",
        bpm: Int? = 120,
        genre: String? = "House",
        album: String = "Album",
        preview: String? = nil,
        duration: Int = 240
    ) -> Song {
        Song(
            id: id, title: id, album: album, artist: "Artist",
            albumId: album, artistId: "artist", track: 1, year: 2024,
            genre: genre, coverArt: nil, duration: duration, bitRate: 320,
            suffix: "flac", contentType: "audio/flac", isDir: false,
            size: 1, path: nil, playCount: 0, mediaType: nil, explicit: false,
            created: nil, preview: preview, bpm: bpm
        )
    }

    // MARK: The plan

    @Test("Four bars at 120 BPM is eight seconds, ending on a bar line")
    func fourBarsAt120() throws {
        let plan = try #require(AutoMixPlanner.plan(
            outgoing: song(bpm: 120), incoming: song(id: "incoming", bpm: 120),
            duration: 240, currentTime: 0
        ))
        #expect(plan.rate == 1)
        #expect(abs(plan.barLength - 2) < 0.0001)
        #expect(abs(plan.blendLength - 8) < 0.0001)
        #expect(abs(plan.startTime - 232) < 0.0001)
    }

    @Test("A blend starts on a bar line, at any tempo")
    func startsOnABarLine() throws {
        for bpm in [70, 90, 100, 128, 140, 174] {
            let plan = try #require(AutoMixPlanner.plan(
                outgoing: song(bpm: bpm), incoming: song(id: "incoming", bpm: bpm),
                duration: 240, currentTime: 0
            ), "no plan at \(bpm) BPM")
            let bars = plan.startTime / plan.barLength
            #expect(abs(bars - bars.rounded()) < 0.0001, "\(bpm) BPM starts off the grid")
            #expect(plan.startTime + plan.blendLength == 240)
            #expect(plan.blendLength >= 6 && plan.blendLength <= 12)
        }
    }

    @Test("A song is stretched only as far as the tempo gate allows")
    func tempoGate() throws {
        let close = try #require(AutoMixPlanner.plan(
            outgoing: song(bpm: 100), incoming: song(id: "incoming", bpm: 105),
            duration: 240, currentTime: 0
        ))
        #expect(abs(close.rate - Float(100.0 / 105.0)) < 0.000001)

        #expect(AutoMixPlanner.plan(
            outgoing: song(bpm: 100), incoming: song(id: "incoming", bpm: 130),
            duration: 240, currentTime: 0
        ) == nil)
    }

    @Test("A half-time tag still matches its double")
    func halfTimeTagsMatch() throws {
        let plan = try #require(AutoMixPlanner.plan(
            outgoing: song(bpm: 85), incoming: song(id: "incoming", bpm: 170),
            duration: 240, currentTime: 0
        ))
        #expect(plan.rate == 1)
    }

    @Test("A tag an octave out is read at the nearer tempo")
    func octaveOutTag() throws {
        let plan = try #require(AutoMixPlanner.plan(
            outgoing: song(bpm: 100), incoming: song(id: "incoming", bpm: 190),
            duration: 240, currentTime: 0
        ))
        #expect(abs(plan.rate - Float(200.0 / 190.0)) < 0.000001)
    }

    @Test("Consecutive songs of one album blend too")
    func sameAlbumBlends() throws {
        #expect(AutoMixPlanner.plan(
            outgoing: song(album: "Record"), incoming: song(id: "incoming", album: "Record"),
            duration: 240, currentTime: 0
        ) != nil)
    }

    // MARK: Falling back to a crossfade

    @Test("A song without a BPM is not blended")
    func noBPM() {
        #expect(AutoMixPlanner.plan(
            outgoing: song(bpm: nil), incoming: song(id: "incoming", bpm: 120),
            duration: 240, currentTime: 0
        ) == nil)
        #expect(AutoMixPlanner.plan(
            outgoing: song(bpm: 0), incoming: song(id: "incoming", bpm: 120),
            duration: 240, currentTime: 0
        ) == nil)
        #expect(AutoMixPlanner.plan(
            outgoing: song(bpm: 120), incoming: song(id: "incoming", bpm: nil),
            duration: 240, currentTime: 0
        ) == nil)
    }

    @Test("Previews, pitch and repeat-one never blend")
    func guardedModes() {
        #expect(AutoMixPlanner.plan(
            outgoing: song(preview: "https://example.com/preview.m4a"),
            incoming: song(id: "incoming"),
            duration: 240, currentTime: 0
        ) == nil)
        #expect(AutoMixPlanner.plan(
            outgoing: song(), incoming: song(id: "incoming", preview: "https://example.com/preview.m4a"),
            duration: 240, currentTime: 0
        ) == nil)
        #expect(AutoMixPlanner.plan(
            outgoing: song(), incoming: song(id: "incoming"),
            duration: 240, currentTime: 0, isPitchAdjusted: true
        ) == nil)
        #expect(AutoMixPlanner.plan(
            outgoing: song(), incoming: song(id: "incoming"),
            duration: 240, currentTime: 0, repeatMode: .one
        ) == nil)
        #expect(AutoMixPlanner.plan(
            outgoing: song(), incoming: song(id: "incoming"),
            duration: 240, currentTime: 0, sleepTimerEndOfSong: true
        ) == nil)
    }

    @Test("Genres with no beat to match, or a beat that must not move, are not blended")
    func genreGuard() {
        #expect(AutoMixPlanner.plan(
            outgoing: song(genre: "Classical"), incoming: song(id: "incoming"),
            duration: 240, currentTime: 0
        ) == nil)
        #expect(AutoMixPlanner.plan(
            outgoing: song(), incoming: song(id: "incoming", genre: "Live Recording"),
            duration: 240, currentTime: 0
        ) == nil, "a performance's tempo moves; it does not beat-match")
        #expect(AutoMixPlanner.plan(
            outgoing: song(), incoming: song(id: "incoming", genre: "Spoken Word"),
            duration: 240, currentTime: 0
        ) == nil)
    }

    @Test("A song too short to blend, or a blend point already passed, has no plan")
    func tooShortOrTooLate() {
        #expect(AutoMixPlanner.plan(
            outgoing: song(duration: 10), incoming: song(id: "incoming", duration: 10),
            duration: 10, currentTime: 0
        ) == nil)
        #expect(AutoMixPlanner.plan(
            outgoing: song(), incoming: song(id: "incoming"),
            duration: 240, currentTime: 239
        ) == nil)
    }
}
