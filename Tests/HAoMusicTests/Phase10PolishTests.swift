import Foundation
import XCTest

@testable import HAoMusic

#if os(iOS)
import CoreMotion
#endif

/// Phase 10 (Coda 0.1.5 polish): the hand-built duration label, the liked-
/// cover marker round-trip, the unified song-shelf column width, the
/// shake-to-rotate jolt detector, and the CoverFlow album-version Hashable
/// fix (primary #12: a tuple array can't be Hashable). Pure logic only:
/// no network, no audio, no catalog writes. @MainActor like the other
/// phase test files; awaited calls never sit inside an XCTAssert.
@MainActor
final class Phase10PolishTests: XCTestCase {

    // MARK: - I13: hand-built duration label

    func testDurationFormatsMinutesAndSeconds() {
        XCTAssertEqual(Formatters.duration(0), "0:00")
        XCTAssertEqual(Formatters.duration(65), "1:05")
        XCTAssertEqual(Formatters.duration(185), "3:05")
        XCTAssertEqual(Formatters.duration(600), "10:00")
        XCTAssertEqual(Formatters.duration(3599), "59:59")
    }

    func testDurationRoundsToNearestSecond() {
        XCTAssertEqual(Formatters.duration(64.6), "1:05")
        XCTAssertEqual(Formatters.duration(64.4), "1:04")
    }

    func testDurationNegativeKeepsTheOldFormatPath() {
        // A seek overshoot: the old String(format:) output, unchanged.
        XCTAssertEqual(Formatters.duration(-65), "-1:-5")
    }

    // MARK: - N1: liked-cover marker

    func testLikedCoverMarkerRoundTrip() {
        let cover = URL(string: "https://example.com/cover.jpg")!
        let marked = cover.markedAsLikedPlaylistCover()
        XCTAssertTrue(marked.isLikedPlaylistCover)
        XCTAssertFalse(cover.isLikedPlaylistCover)
        // Marking twice is idempotent; unmarking restores the bare URL.
        XCTAssertEqual(marked.markedAsLikedPlaylistCover(), marked)
        XCTAssertEqual(marked.removingLikedPlaylistCoverMarker(), cover)
    }

    func testLikedCoverMarkerNeverReachesFetchOrDiskKey() {
        let cover = URL(string: "https://example.com/cover.jpg")!
        let marked = cover.markedAsLikedPlaylistCover()
        XCTAssertEqual(marked.imageSourceURL, cover)
    }

    func testLikedCoverMarkerSurvivesResize() {
        let marked = URL(string: "https://example.com/cover.jpg")!
            .markedAsLikedPlaylistCover().absoluteString
        let resized = marked.resizedImageURL(384)
        XCTAssertNotNil(resized)
        XCTAssertEqual(resized?.isLikedPlaylistCover, true)
    }

    // MARK: - I10: one song-shelf column width

    func testSongShelfColumnWidth() {
        // 420pt phone: 86% of the screen minus the insets, 240pt floor.
        XCTAssertEqual(Theme.Layout.songShelfColumnWidth(availableWidth: 420),
                       319.92, accuracy: 0.01)
        XCTAssertEqual(Theme.Layout.songShelfColumnWidth(availableWidth: 200),
                       240, accuracy: 0.01)
        XCTAssertEqual(Theme.Layout.songShelfColumnWidth(availableWidth: 1000),
                       818.72, accuracy: 0.01)
    }

    // MARK: - #12: album versions are Hashable (tuples are not)

    func testAlbumTargetIsHashable() {
        let a = CoverFlowTarget.album(
            [CoverFlowAlbumVersion(provider: .netease, id: 3)], name: "叶惠美")
        let b = CoverFlowTarget.album(
            [CoverFlowAlbumVersion(provider: .netease, id: 3)], name: "叶惠美")
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.hashValue, b.hashValue)
        var seen: Set<CoverFlowTarget> = []
        seen.insert(a)
        XCTAssertTrue(seen.contains(b))
    }

#if os(iOS)
    // MARK: - N12: shake-to-rotate jolt detection

    func testIsJoltNeedsPastThreshold() {
        XCTAssertTrue(ShakeToRotate.isJolt(userAcceleration: CMAcceleration(x: 1.2, y: 0, z: 0)))
        XCTAssertTrue(ShakeToRotate.isJolt(userAcceleration: CMAcceleration(x: 0, y: 0, z: -1.5)))
        XCTAssertFalse(ShakeToRotate.isJolt(userAcceleration: CMAcceleration(x: 0.5, y: 0.5, z: 0.5)))
        XCTAssertFalse(ShakeToRotate.isJolt(userAcceleration: CMAcceleration(x: 0, y: 0, z: 0)))
        // Exactly at the threshold is not a jolt (strictly greater).
        XCTAssertFalse(ShakeToRotate.isJolt(userAcceleration: CMAcceleration(x: 1.1, y: 0, z: 0)))
    }

    func testRecentJoltsDropsStaleOnes() {
        let now = Date()
        let times = [now.addingTimeInterval(-1.0), now.addingTimeInterval(-0.3), now]
        XCTAssertEqual(ShakeToRotate.recentJolts(times, at: now).count, 2)
        XCTAssertEqual(ShakeToRotate.recentJolts([], at: now).count, 0)
    }
#endif
}
