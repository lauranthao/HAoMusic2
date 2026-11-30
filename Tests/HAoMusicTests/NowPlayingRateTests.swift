import Foundation
import MediaPlayer
import XCTest

@testable import HAoMusic

/// Lock-screen playback-rate truth tests (Phase 6, W3).
///
/// Xcode-only: `NowPlayingManager` imports AVFoundation, Combine and
/// MediaPlayer, none of which exists in the Linux Swift toolchain, so these
/// tests cannot compile on Linux. Run them with `xcodebuild test` (see the
/// Bitrise plan in the coordinator's report). No audio is ever played here:
/// the tests only call the real `updateMetadata(for:duration:playbackRate:)`
/// / `updateElapsed(_:rate:)` on the real `NowPlayingManager.shared` and
/// read back the center the manager actually publishes to
/// (`publishedInfoCenter`) — the same surface the lock screen and Control
/// Center read. NOTE: do NOT read `MPNowPlayingInfoCenter.default()` here:
/// the test host launches the app, PlayerService attaches with a real
/// AVPlayer, so a session exists and the manager publishes to the
/// session's own center, not the default one (primary #19: all 5 tests
/// failed reading `.default()` — state stopped, rate and title nil).
///
/// The track is built with `Track(localID:...)`, whose album has no cover
/// URL, so `updateMetadata` returns after publishing (no artwork fetch,
/// no network, no `ImageCache` traffic).
@MainActor
final class NowPlayingRateTests: XCTestCase {

    private func makeTrack() -> Track {
        Track(localID: -999, name: "测试歌曲", artist: "测试歌手", album: "测试专辑", durationMS: 200_000)
    }

    private var infoCenter: MPNowPlayingInfoCenter { NowPlayingManager.shared.publishedInfoCenter }

    override func setUp() {
        super.setUp()
        NowPlayingManager.shared.clear()
    }

    override func tearDown() {
        NowPlayingManager.shared.clear()
        super.tearDown()
    }

    private func publishedRate() -> Double? {
        infoCenter.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double
    }

    // MARK: - updateMetadata rate truth

    func testRateZeroShowsPausedOnLockScreen() {
        NowPlayingManager.shared.updateMetadata(for: makeTrack(), duration: 200, playbackRate: 0)

        XCTAssertEqual(infoCenter.playbackState, .paused,
                       "playbackRate 0 must publish MPNowPlayingPlaybackState.paused — the lock screen must not claim playback while a track is still resolving (05-F10)")
        XCTAssertEqual(publishedRate(), 0,
                       "the published MPNowPlayingInfoPropertyPlaybackRate must be 0")
        XCTAssertEqual(infoCenter.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "测试歌曲",
                       "metadata must still be published (title) even while paused at rate 0")
    }

    func testRateOneShowsPlayingOnLockScreen() {
        NowPlayingManager.shared.updateMetadata(for: makeTrack(), duration: 200, playbackRate: 1.0)

        XCTAssertEqual(infoCenter.playbackState, .playing,
                       "playbackRate 1.0 must publish MPNowPlayingPlaybackState.playing")
        XCTAssertEqual(publishedRate(), 1.0,
                       "the published MPNowPlayingInfoPropertyPlaybackRate must be 1.0")
    }

    func testDefaultRateShowsPlayingOnLockScreen() {
        // The default parameter (1.0) preserves every existing call site:
        // omitting playbackRate must behave exactly like passing 1.0.
        NowPlayingManager.shared.updateMetadata(for: makeTrack(), duration: 200)

        XCTAssertEqual(infoCenter.playbackState, .playing,
                       "omitting playbackRate must default to playing (rate 1.0)")
        XCTAssertEqual(publishedRate(), 1.0,
                       "the default published playback rate must be 1.0")
    }

    // MARK: - updateElapsed rate truth (same table, resume path)

    func testUpdateElapsedRateZeroShowsPaused() {
        NowPlayingManager.shared.updateMetadata(for: makeTrack(), duration: 200, playbackRate: 1.0)
        XCTAssertEqual(infoCenter.playbackState, .playing, "precondition: playing after metadata at rate 1.0")

        NowPlayingManager.shared.updateElapsed(10, rate: 0)

        XCTAssertEqual(infoCenter.playbackState, .paused,
                       "updateElapsed with rate 0 (pause / queue restore without resume, 05-F2) must show paused")
        XCTAssertEqual(publishedRate(), 0,
                       "the published playback rate must drop to 0 after updateElapsed(rate: 0)")
    }

    func testUpdateElapsedRateOneShowsPlaying() {
        NowPlayingManager.shared.updateMetadata(for: makeTrack(), duration: 200, playbackRate: 0)
        XCTAssertEqual(infoCenter.playbackState, .paused, "precondition: paused after metadata at rate 0")

        NowPlayingManager.shared.updateElapsed(10, rate: 1.0)

        XCTAssertEqual(infoCenter.playbackState, .playing,
                       "updateElapsed with rate 1.0 (resume) must show playing")
        XCTAssertEqual(publishedRate(), 1.0,
                       "the published playback rate must rise to 1.0 after updateElapsed(rate: 1.0)")
    }
}
