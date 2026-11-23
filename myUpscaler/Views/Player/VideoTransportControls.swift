import SwiftUI
import AVFoundation

/// Play and pause, frame steps, and one timeline shared by every picture on screen. The slider keeps its own
/// position while it is being dragged, so playback ticks never move the thumb under the pointer.
struct VideoTransportControls: View {
    let player: AVPlayer
    let duration: Double
    let isPlaying: Bool
    let togglePlayback: () -> Void
    let pausePlayback: () -> Void
    let seek: (Double, Bool) -> Void
    let step: (Int) -> Void

    @State private var position = 0.0
    @State private var isTracking = false
    @State private var resumesAfterScrub = false
    @State private var lastPreviewSeek = Date.distantPast
    @State private var timeObserver: Any?
    @State private var observerPlayer: AVPlayer?

    /// A drag sends a preview seek at most this often; the position it ends on is always sent.
    static let previewSeekInterval = 0.08

    private var usableDuration: Double {
        duration.isFinite && duration > 0 ? duration : 0
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: togglePlayback) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isPlaying ? "Pause (Space)" : "Play (Space)")
            .accessibilityLabel(isPlaying ? "Pause" : "Play")

            Button { step(-1) } label: {
                Image(systemName: "backward.frame.fill").frame(width: 24, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isPlaying || usableDuration <= 0)
            .help("Previous frame (Left Arrow, while paused)")
            .accessibilityLabel("Previous frame")

            Button { step(1) } label: {
                Image(systemName: "forward.frame.fill").frame(width: 24, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isPlaying || usableDuration <= 0)
            .help("Next frame (Right Arrow, while paused)")
            .accessibilityLabel("Next frame")

            Slider(value: Binding(
                get: { position },
                set: { proposed in
                    position = VideoPlaybackPosition.clamped(proposed, duration: usableDuration)
                    if isTracking {
                        if Date().timeIntervalSince(lastPreviewSeek) >= Self.previewSeekInterval {
                            lastPreviewSeek = Date()
                            seek(position, false)
                        }
                    } else {
                        // Keyboard and assistive adjustments have no touch-down and touch-up to commit them.
                        seek(position, isPlaying)
                    }
                }
            ), in: 0...max(usableDuration, 0.001), onEditingChanged: { tracking in
                isTracking = tracking
                if tracking {
                    resumesAfterScrub = isPlaying
                    pausePlayback()
                } else {
                    seek(position, resumesAfterScrub)
                }
            })
            .disabled(usableDuration <= 0)
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(VideoPlaybackPosition.label(position, duration: usableDuration)) of \(VideoPlaybackPosition.label(usableDuration))")

            Text("\(VideoPlaybackPosition.label(position, duration: usableDuration)) / \(VideoPlaybackPosition.label(usableDuration))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
        }
        .onAppear(perform: attachObserver)
        .onChange(of: ObjectIdentifier(player)) { _, _ in attachObserver() }
        .onDisappear(perform: removeObserver)
    }

    private func attachObserver() {
        removeObserver()
        observerPlayer = player
        position = VideoPlaybackPosition.clamped(player.currentTime().seconds, duration: usableDuration)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { time in
            MainActor.assumeIsolated {
                guard !isTracking else { return }
                position = VideoPlaybackPosition.clamped(time.seconds, fallback: position, duration: usableDuration)
            }
        }
    }

    private func removeObserver() {
        if let timeObserver { observerPlayer?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        observerPlayer = nil
    }
}
