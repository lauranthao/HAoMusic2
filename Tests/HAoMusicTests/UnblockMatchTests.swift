import XCTest

#if canImport(HAoMusic)
@testable import HAoMusic
#endif

/// Tests for `AudioSourceTrackMatcher` (`AudioSourceProvider.swift`) — the
/// "same recording, not just the same title" rule used when an unlock source
/// searches for a track.
///
/// Fixtures use the real `Track(localID:name:artist:album:durationMS:)`
/// initializer from the repo; `bestMatch` candidates are plain test structs
/// fed through its title/artist/album/durationMS closures.
final class UnblockMatchTests: XCTestCase {

    private struct Candidate: Equatable {
        let title: String
        let artist: String
        let album: String
        let durationMS: Int
    }

    private func track(
        name: String = "晴天",
        artist: String = "周杰伦",
        album: String = "叶惠美",
        durationMS: Int = 269_000
    ) -> Track {
        Track(localID: -1, name: name, artist: artist, album: album, durationMS: durationMS)
    }

    private func candidate(
        title: String = "晴天",
        artist: String = "周杰伦",
        album: String = "叶惠美",
        durationMS: Int = 269_000
    ) -> Candidate {
        Candidate(title: title, artist: artist, album: album, durationMS: durationMS)
    }

    private func matches(track: Track, candidate: Candidate) -> Bool {
        AudioSourceTrackMatcher.matches(
            track: track,
            title: candidate.title,
            artist: candidate.artist,
            album: candidate.album,
            durationMS: candidate.durationMS
        )
    }

    private func bestMatch(track: Track, candidates: [Candidate]) -> Candidate? {
        AudioSourceTrackMatcher.bestMatch(
            track: track,
            candidates: candidates,
            title: \.title,
            artist: \.artist,
            album: \.album,
            durationMS: \.durationMS
        )
    }

    // MARK: - matches: known durations

    func testMatchesExactHitWithKnownDurations() {
        XCTAssertTrue(
            matches(track: track(), candidate: candidate()),
            "identical title/artist/album/duration must match"
        )
    }

    func testMatchesDurationDifferenceExactlyFiveSecondsMatches() {
        XCTAssertTrue(
            matches(track: track(), candidate: candidate(durationMS: 274_000)),
            "a 5000 ms difference is within the 5-second tolerance"
        )
    }

    func testMatchesDurationDifferenceJustOverFiveSecondsRejects() {
        XCTAssertFalse(
            matches(track: track(), candidate: candidate(durationMS: 274_001)),
            "a 5001 ms difference exceeds the 5-second tolerance and must not match"
        )
    }

    func testMatchesIgnoresAlbumWhenBothDurationsKnown() {
        XCTAssertTrue(
            matches(track: track(), candidate: candidate(album: "完全不同的专辑")),
            "when both sides know the length, the album is not consulted"
        )
    }

    // MARK: - matches: unknown durations require the title/artist/album triple

    func testMatchesUnknownDurationsRequireAlbumTriple() {
        XCTAssertTrue(
            matches(
                track: track(durationMS: 0),
                candidate: candidate(durationMS: 0)
            ),
            "with no length on either side, a title/artist/album triple must match"
        )
    }

    func testMatchesUnknownDurationsRejectTitleAndArtistAlone() {
        XCTAssertFalse(
            matches(
                track: track(durationMS: 0),
                candidate: candidate(album: "另一张专辑", durationMS: 0)
            ),
            "with no length on either side, title + artist alone must not match — the album is the only guard against a different recording"
        )
    }

    func testMatchesTrackDurationUnknownStillRequiresAlbum() {
        XCTAssertFalse(
            matches(
                track: track(durationMS: 0),
                candidate: candidate(album: "另一张专辑", durationMS: 269_000)
            ),
            "track length unknown, candidate length known, album differs: must not match"
        )
        XCTAssertTrue(
            matches(
                track: track(durationMS: 0),
                candidate: candidate(durationMS: 269_000)
            ),
            "track length unknown, candidate length known, album agrees: must match"
        )
    }

    func testMatchesCandidateDurationUnknownStillRequiresAlbum() {
        XCTAssertFalse(
            matches(
                track: track(),
                candidate: candidate(album: "另一张专辑", durationMS: 0)
            ),
            "candidate length unknown, track length known, album differs: must not match"
        )
        XCTAssertTrue(
            matches(
                track: track(),
                candidate: candidate(durationMS: 0)
            ),
            "candidate length unknown, track length known, album agrees: must match"
        )
    }

    // MARK: - matches: title / artist guards

    func testMatchesTitleMismatchRejects() {
        XCTAssertFalse(
            matches(track: track(), candidate: candidate(title: "七里香")),
            "a different title must not match even when artist/album/duration agree"
        )
    }

    func testMatchesArtistMismatchRejects() {
        XCTAssertFalse(
            matches(track: track(), candidate: candidate(artist: "林俊杰")),
            "a different artist must not match even when title/album/duration agree"
        )
    }

    func testMatchesEmptyArtistNeverMatches() {
        XCTAssertFalse(
            matches(
                track: track(artist: ""),
                candidate: candidate(artist: "")
            ),
            "a track with no artist must never match — there is nothing to compare against"
        )
    }

    func testMatchesEmptyAlbumNeverMatchesOnTriplePath() {
        XCTAssertFalse(
            matches(
                track: track(album: "", durationMS: 0),
                candidate: candidate(album: "", durationMS: 0)
            ),
            "on the length-less triple path, an empty album must not count as agreement"
        )
    }

    func testMatchesCandidateArtistListContainsTrackArtist() {
        XCTAssertTrue(
            matches(track: track(), candidate: candidate(artist: "周杰伦 / 方文山")),
            "a candidate artist list containing the track artist must match"
        )
        XCTAssertTrue(
            matches(track: track(), candidate: candidate(artist: "周杰伦&方文山")),
            "the '&' artist separator must also be recognised"
        )
    }

    // MARK: - matches: version conflicts
    //
    // NOTE (finding for the coordinator): these cases are rejected in
    // practice by the normalised-title check ("晴天live" != "晴天"), not by
    // `hasVersionConflict` — that check is unreachable as written, because
    // it compares marker sets derived from the same two normalised strings
    // the title guard just proved equal, so the sets can never differ.
    // The tests below pin the required OUTCOME (a live/remix/伴奏 hit must
    // not match the studio recording); the dead check itself is reported
    // separately rather than fixed here.

    func testMatchesVersionConflictLiveRejects() {
        XCTAssertFalse(
            matches(track: track(), candidate: candidate(title: "晴天 (Live)")),
            "a live version must not match the studio recording"
        )
    }

    func testMatchesVersionConflictRemixRejects() {
        XCTAssertFalse(
            matches(track: track(name: "夜曲"), candidate: candidate(title: "夜曲 (Remix)")),
            "a remix must not match the original recording"
        )
    }

    func testMatchesVersionConflictAccompanimentRejects() {
        XCTAssertFalse(
            matches(track: track(name: "月光"), candidate: candidate(title: "月光 (伴奏)")),
            "an accompaniment (伴奏) version must not match the original recording"
        )
    }

    func testMatchesVersionConflictStudioCandidateAgainstLiveTrackRejects() {
        XCTAssertFalse(
            matches(track: track(name: "晴天 (Live)"), candidate: candidate(title: "晴天")),
            "the studio version must not match a live track either — the conflict is symmetric"
        )
    }

    func testMatchesSameVersionMarkerOnBothSidesMatches() {
        XCTAssertTrue(
            matches(track: track(name: "晴天 (Live)"), candidate: candidate(title: "晴天 Live")),
            "when both sides carry the same version marker, there is no conflict"
        )
    }

    // MARK: - matches: normalisation

    func testMatchesNormalizesCaseAndPunctuation() {
        XCTAssertTrue(
            matches(
                track: track(name: "Hello", artist: "Adele", album: "25", durationMS: 295_000),
                candidate: candidate(title: "hello!", artist: "Adele", album: "25", durationMS: 295_000)
            ),
            "matching is case- and punctuation-insensitive"
        )
    }

    // MARK: - bestMatch

    func testBestMatchPicksClosestDuration() {
        let target = track()
        let far = candidate(durationMS: 265_000)
        let closest = candidate(durationMS: 270_000)
        let alsoFar = candidate(durationMS: 273_000)
        XCTAssertEqual(
            bestMatch(track: target, candidates: [far, alsoFar, closest]),
            closest,
            "bestMatch must pick the matching hit whose length is closest to the track, not the first hit"
        )
    }

    func testBestMatchRanksUnknownDurationAfterTimed() {
        let target = track()
        let unknown = candidate(durationMS: 0)
        let timed = candidate(durationMS: 271_000)
        XCTAssertEqual(
            bestMatch(track: target, candidates: [unknown, timed]),
            timed,
            "a length-unknown triple match must rank after every timed hit, even when it comes first"
        )
        XCTAssertEqual(
            bestMatch(track: target, candidates: [timed, unknown]),
            timed,
            "a length-unknown triple match must rank after every timed hit regardless of order"
        )
    }

    func testBestMatchReturnsUnknownDurationWhenItIsTheOnlyMatch() {
        let target = track()
        let unknown = candidate(durationMS: 0)
        XCTAssertEqual(
            bestMatch(track: target, candidates: [unknown]),
            unknown,
            "when only a length-unknown triple match exists, it is still a match"
        )
    }

    func testBestMatchReturnsNilWhenNothingMatches() {
        XCTAssertNil(
            bestMatch(track: track(), candidates: [candidate(title: "七里香"), candidate(title: "夜曲")]),
            "bestMatch must return nil when no candidate is the same recording"
        )
    }

    func testBestMatchSkipsVersionConflicts() {
        let target = track()
        // The live version is closest in length but is a different recording;
        // the studio version is further away and must win.
        let live = candidate(title: "晴天 (Live)", durationMS: 269_050)
        let studio = candidate(durationMS: 270_000)
        XCTAssertEqual(
            bestMatch(track: target, candidates: [live, studio]),
            studio,
            "bestMatch must skip version-conflicting hits even when they are closest in length"
        )
    }

    func testBestMatchEmptyCandidatesReturnsNil() {
        XCTAssertNil(
            bestMatch(track: track(), candidates: []),
            "bestMatch must return nil for an empty candidate list"
        )
    }

#if os(Linux)
    static var allTests: [(String, (UnblockMatchTests) -> () throws -> Void)] {
        [
            ("testMatchesExactHitWithKnownDurations", testMatchesExactHitWithKnownDurations),
            ("testMatchesDurationDifferenceExactlyFiveSecondsMatches", testMatchesDurationDifferenceExactlyFiveSecondsMatches),
            ("testMatchesDurationDifferenceJustOverFiveSecondsRejects", testMatchesDurationDifferenceJustOverFiveSecondsRejects),
            ("testMatchesIgnoresAlbumWhenBothDurationsKnown", testMatchesIgnoresAlbumWhenBothDurationsKnown),
            ("testMatchesUnknownDurationsRequireAlbumTriple", testMatchesUnknownDurationsRequireAlbumTriple),
            ("testMatchesUnknownDurationsRejectTitleAndArtistAlone", testMatchesUnknownDurationsRejectTitleAndArtistAlone),
            ("testMatchesTrackDurationUnknownStillRequiresAlbum", testMatchesTrackDurationUnknownStillRequiresAlbum),
            ("testMatchesCandidateDurationUnknownStillRequiresAlbum", testMatchesCandidateDurationUnknownStillRequiresAlbum),
            ("testMatchesTitleMismatchRejects", testMatchesTitleMismatchRejects),
            ("testMatchesArtistMismatchRejects", testMatchesArtistMismatchRejects),
            ("testMatchesEmptyArtistNeverMatches", testMatchesEmptyArtistNeverMatches),
            ("testMatchesEmptyAlbumNeverMatchesOnTriplePath", testMatchesEmptyAlbumNeverMatchesOnTriplePath),
            ("testMatchesCandidateArtistListContainsTrackArtist", testMatchesCandidateArtistListContainsTrackArtist),
            ("testMatchesVersionConflictLiveRejects", testMatchesVersionConflictLiveRejects),
            ("testMatchesVersionConflictRemixRejects", testMatchesVersionConflictRemixRejects),
            ("testMatchesVersionConflictAccompanimentRejects", testMatchesVersionConflictAccompanimentRejects),
            ("testMatchesVersionConflictStudioCandidateAgainstLiveTrackRejects", testMatchesVersionConflictStudioCandidateAgainstLiveTrackRejects),
            ("testMatchesSameVersionMarkerOnBothSidesMatches", testMatchesSameVersionMarkerOnBothSidesMatches),
            ("testMatchesNormalizesCaseAndPunctuation", testMatchesNormalizesCaseAndPunctuation),
            ("testBestMatchPicksClosestDuration", testBestMatchPicksClosestDuration),
            ("testBestMatchRanksUnknownDurationAfterTimed", testBestMatchRanksUnknownDurationAfterTimed),
            ("testBestMatchReturnsUnknownDurationWhenItIsTheOnlyMatch", testBestMatchReturnsUnknownDurationWhenItIsTheOnlyMatch),
            ("testBestMatchReturnsNilWhenNothingMatches", testBestMatchReturnsNilWhenNothingMatches),
            ("testBestMatchSkipsVersionConflicts", testBestMatchSkipsVersionConflicts),
            ("testBestMatchEmptyCandidatesReturnsNil", testBestMatchEmptyCandidatesReturnsNil),
        ]
    }
#endif
}
