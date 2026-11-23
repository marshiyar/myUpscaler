import Foundation

/// Which picture the player shows: the imported video, the exported result, or both together.
nonisolated enum VideoPlaybackPresentation: Equatable, Sendable {
    case original, result, comparison
}

nonisolated struct VideoPlaybackSnapshot: Equatable, Sendable {
    let seconds: Double
    let isPlaying: Bool
}

/// Where playback continues when the presentation changes. The player being left is the one that was on screen,
/// so its clock wins over the hidden player's stale one; a comparison follows its primary (original) player.
nonisolated struct VideoPlaybackTransition: Equatable, Sendable {
    let seconds: Double
    let resumesPlayback: Bool

    init(from presentation: VideoPlaybackPresentation,
         input: VideoPlaybackSnapshot?,
         output: VideoPlaybackSnapshot?,
         fallbackTime: Double,
         duration: Double) {
        let previous = presentation == .result ? (output ?? input) : (input ?? output)
        seconds = VideoPlaybackPosition.clamped(previous?.seconds ?? fallbackTime, fallback: fallbackTime, duration: duration)
        resumesPlayback = previous?.isPlaying ?? false
    }
}

nonisolated enum VideoPlaybackPosition {
    /// `seconds` limited to the clip. A clock that is not a finite number keeps the last known position.
    static func clamped(_ seconds: Double, fallback: Double = 0, duration: Double) -> Double {
        let proposed = seconds.isFinite ? seconds : (fallback.isFinite ? fallback : 0)
        let maximum = duration.isFinite && duration > 0 ? duration : max(0, proposed)
        return min(max(0, proposed), maximum)
    }

    /// Where Play starts: a clip that was left at its end starts again from the beginning.
    static func playbackStart(_ seconds: Double, duration: Double) -> Double {
        let position = clamped(seconds, duration: duration)
        return duration.isFinite && duration > 0 && position >= max(0, duration - 0.05) ? 0 : position
    }

    /// The index in `times` (ascending) that lies closest to `seconds`, or nil for an empty list.
    static func nearestIndex(of seconds: Double, in times: [Double]) -> Int? {
        guard seconds.isFinite, !times.isEmpty else { return nil }
        var best = 0
        for index in times.indices where abs(times[index] - seconds) < abs(times[best] - seconds) { best = index }
        return best
    }

    /// `m:ss.cc` (`h:mm:ss.cc` from one hour) so that a single frame step is visible in the label.
    static func label(_ seconds: Double, duration: Double = 0) -> String {
        let value = clamped(seconds, duration: duration)
        let centiseconds = Int((value * 100).rounded(.down))
        let whole = centiseconds / 100
        let fraction = centiseconds % 100
        if whole >= 3_600 {
            return String(format: "%d:%02d:%02d.%02d", whole / 3_600, (whole / 60) % 60, whole % 60, fraction)
        }
        return String(format: "%d:%02d.%02d", whole / 60, whole % 60, fraction)
    }
}
