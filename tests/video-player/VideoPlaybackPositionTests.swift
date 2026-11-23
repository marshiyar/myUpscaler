import XCTest

nonisolated final class VideoPlaybackPositionTests: XCTestCase {
    func testLeavingResultKeepsItsPositionInsteadOfTheHiddenOriginals() {
        let transition = VideoPlaybackTransition(from: .result,
            input: .init(seconds: 0, isPlaying: false), output: .init(seconds: 28.5, isPlaying: true),
            fallbackTime: 0, duration: 60)
        XCTAssertEqual(transition.seconds, 28.5)
        XCTAssertTrue(transition.resumesPlayback)
    }

    func testLeavingOriginalUsesTheOriginalPosition() {
        let transition = VideoPlaybackTransition(from: .original,
            input: .init(seconds: 8.25, isPlaying: false), output: .init(seconds: 41, isPlaying: true),
            fallbackTime: 0, duration: 60)
        XCTAssertEqual(transition.seconds, 8.25)
        XCTAssertFalse(transition.resumesPlayback)
    }

    func testComparisonFollowsTheOriginalDespiteResultDrift() {
        let transition = VideoPlaybackTransition(from: .comparison,
            input: .init(seconds: 12.75, isPlaying: true), output: .init(seconds: 12.1, isPlaying: true),
            fallbackTime: 0, duration: 60)
        XCTAssertEqual(transition.seconds, 12.75)
        XCTAssertTrue(transition.resumesPlayback)
    }

    func testChangingViewAtTheEndDoesNotRestartUntilPlayIsPressed() {
        let transition = VideoPlaybackTransition(from: .result,
            input: nil, output: .init(seconds: 60, isPlaying: false), fallbackTime: 0, duration: 60)
        XCTAssertEqual(transition.seconds, 60)
        XCTAssertFalse(transition.resumesPlayback)
        XCTAssertEqual(VideoPlaybackPosition.playbackStart(transition.seconds, duration: 60), 0)
    }

    func testInvalidClockKeepsTheLastPositionAndRespectsTheClip() {
        XCTAssertEqual(VideoPlaybackPosition.clamped(.nan, fallback: 12, duration: 60), 12)
        XCTAssertEqual(VideoPlaybackPosition.clamped(.infinity, fallback: .nan, duration: 60), 0)
        XCTAssertEqual(VideoPlaybackPosition.clamped(-3, duration: 60), 0)
        XCTAssertEqual(VideoPlaybackPosition.clamped(70, duration: 60), 60)
        XCTAssertEqual(VideoPlaybackPosition.clamped(12, duration: .nan), 12)
    }

    func testMissingPlayerKeepsTheAvailableClockAndInventsNoPlayback() {
        let missingOutput = VideoPlaybackTransition(from: .result,
            input: .init(seconds: 6, isPlaying: false), output: nil, fallbackTime: 9, duration: 60)
        XCTAssertEqual(missingOutput.seconds, 6)
        XCTAssertFalse(missingOutput.resumesPlayback)
        let noPlayers = VideoPlaybackTransition(from: .comparison, input: nil, output: nil, fallbackTime: 9, duration: 60)
        XCTAssertEqual(noPlayers.seconds, 9)
        XCTAssertFalse(noPlayers.resumesPlayback)
    }

    func testPlayContinuesFromTheScrubbedPositionAndSupportsUnknownDuration() {
        XCTAssertEqual(VideoPlaybackPosition.playbackStart(23.4, duration: 60), 23.4)
        XCTAssertEqual(VideoPlaybackPosition.playbackStart(23.4, duration: 0), 23.4)
        XCTAssertEqual(VideoPlaybackPosition.playbackStart(.infinity, duration: .nan), 0)
    }

    func testNearestIndexPicksTheClosestFrameTime() {
        let times = [0, 0.5, 1.0, 1.5]
        XCTAssertEqual(VideoPlaybackPosition.nearestIndex(of: 0.6, in: times), 1)
        XCTAssertEqual(VideoPlaybackPosition.nearestIndex(of: 99, in: times), 3)
        XCTAssertEqual(VideoPlaybackPosition.nearestIndex(of: -4, in: times), 0)
        XCTAssertNil(VideoPlaybackPosition.nearestIndex(of: 1, in: []))
        XCTAssertNil(VideoPlaybackPosition.nearestIndex(of: .nan, in: times))
    }

    func testTimeLabelShowsCentisecondsSoSingleFramesAreVisible() {
        XCTAssertEqual(VideoPlaybackPosition.label(0), "0:00.00")
        XCTAssertEqual(VideoPlaybackPosition.label(1.0 / 30), "0:00.03")
        XCTAssertEqual(VideoPlaybackPosition.label(75.5), "1:15.50")
        XCTAssertEqual(VideoPlaybackPosition.label(3_723.04), "1:02:03.04")
        XCTAssertEqual(VideoPlaybackPosition.label(99, duration: 8), "0:08.00")
        XCTAssertEqual(VideoPlaybackPosition.label(.nan), "0:00.00")
    }
}
