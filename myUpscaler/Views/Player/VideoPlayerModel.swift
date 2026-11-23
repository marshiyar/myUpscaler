import AVFoundation
import Combine
import Foundation

/// The players behind the preview: one for the imported video and, once an export has produced a file, one for
/// the result. Everything the views show (play state, view, comparison layout) lives here; the views only draw it.
///
/// Only the players of the current presentation run. The others stay parked and are moved to the shared position
/// when the presentation changes, so Original, Result and the comparison always continue at the same timestamp.
@MainActor
final class VideoPlayerModel: ObservableObject {
    enum Availability: Equatable { case none, loading, ready, unplayable }

    enum ComparisonLayout: String, CaseIterable, Identifiable {
        case sideBySide = "Side by side", wipe = "Wipe"
        var id: String { rawValue }
    }

    @Published private(set) var availability: Availability = .none
    @Published private(set) var inputPlayer: AVPlayer?
    @Published private(set) var outputPlayer: AVPlayer?
    @Published private(set) var isPlaying = false
    @Published private(set) var presentation: VideoPlaybackPresentation = .original
    @Published private(set) var inputDuration = 0.0
    @Published private(set) var outputDuration = 0.0
    @Published private(set) var aspectRatio: CGFloat = 16.0 / 9.0
    @Published var comparisonLayout: ComparisonLayout = .sideBySide

    private var inputURL: URL?
    private var outputURL: URL?
    private var frameDuration = 1.0 / 30
    private var lastTime = 0.0
    private var loadGeneration = 0
    private var outputGeneration = 0
    private var seekGeneration = 0
    private var loadTask: Task<Void, Never>?
    private var outputTask: Task<Void, Never>?
    private var seekTask: Task<Void, Never>?
    private var stepTask: Task<Void, Never>?
    private let inputHooks = Hooks()
    private let outputHooks = Hooks()

    /// What is attached to one player, removed together with it.
    private final class Hooks {
        var end: NSObjectProtocol?
        var status: AnyCancellable?
        var clock: (player: AVPlayer, token: Any)?

        func remove() {
            if let end { NotificationCenter.default.removeObserver(end) }
            end = nil
            status?.cancel()
            status = nil
            if let clock { clock.player.removeTimeObserver(clock.token) }
            clock = nil
        }
    }

    // MARK: - What is on screen

    var hasResult: Bool { outputPlayer != nil }

    /// The player whose clock drives the timeline.
    var referencePlayer: AVPlayer? {
        switch presentation {
        case .original: inputPlayer
        case .result: outputPlayer ?? inputPlayer
        case .comparison: inputPlayer ?? outputPlayer
        }
    }

    var visiblePlayers: [AVPlayer] {
        switch presentation {
        case .original: [inputPlayer].compactMap { $0 }
        case .result: [outputPlayer ?? inputPlayer].compactMap { $0 }
        case .comparison: [inputPlayer, outputPlayer].compactMap { $0 }
        }
    }

    var duration: Double {
        switch presentation {
        case .original: inputDuration
        case .result: outputDuration > 0 ? outputDuration : inputDuration
        case .comparison: outputDuration > 0 ? min(inputDuration, outputDuration) : inputDuration
        }
    }

    /// The current position, from the player that drives the timeline.
    var playheadSeconds: Double {
        let seconds = referencePlayer?.currentTime().seconds ?? lastTime
        return VideoPlaybackPosition.clamped(seconds, fallback: lastTime, duration: duration)
    }

    // MARK: - Media

    /// Loads `url` for playback; nil, or a different video, releases the players of the previous one first.
    func setInput(_ url: URL?) {
        guard url != inputURL else { return }
        releaseAll()
        inputURL = url
        guard let url else { return }
        availability = .loading
        loadGeneration += 1
        let generation = loadGeneration
        let asset = AVURLAsset(url: url)
        loadTask = Task { [weak self] in
            let media = await Self.load(asset)
            guard let self, !Task.isCancelled, generation == self.loadGeneration else { return }
            self.installInput(asset, media)
        }
    }

    /// The exported file, once it exists; nil removes the result (and with it Result and the comparison).
    func setOutput(_ url: URL?) {
        guard url != outputURL else { return }
        dropOutput()
        outputURL = url
        loadOutputIfNeeded()
    }

    /// Stops and releases every player.
    func teardown() { releaseAll() }

    private struct LoadedMedia: Sendable {
        var playable = false
        var duration = 0.0
        var aspect: CGFloat?
        var frameDuration: Double?
    }

    private nonisolated static func load(_ asset: AVURLAsset) async -> LoadedMedia {
        guard let playable = try? await asset.load(.isPlayable), playable,
              let length = try? await asset.load(.duration).seconds, length.isFinite, length > 0 else { return LoadedMedia() }
        var media = LoadedMedia(playable: true, duration: length)
        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            if let size = try? await track.load(.naturalSize), let transform = try? await track.load(.preferredTransform) {
                let shown = CGRect(origin: .zero, size: size).applying(transform)
                if shown.width > 0, shown.height > 0 { media.aspect = shown.width / shown.height }
            }
            if let rate = try? await track.load(.nominalFrameRate), rate > 0 { media.frameDuration = 1 / Double(rate) }
        }
        return media
    }

    private func makePlayer(_ asset: AVURLAsset, muted: Bool) -> AVPlayer {
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player.actionAtItemEnd = .pause
        player.isMuted = muted
        return player
    }

    private func installInput(_ asset: AVURLAsset, _ media: LoadedMedia) {
        guard media.playable else {
            availability = .unplayable
            return
        }
        inputDuration = media.duration
        aspectRatio = media.aspect ?? 16.0 / 9.0
        frameDuration = media.frameDuration ?? 1.0 / 30
        let player = makePlayer(asset, muted: false)
        observe(player, hooks: inputHooks, isInput: true)
        inputPlayer = player
        availability = .ready
        updateAudioRoute()
        loadOutputIfNeeded()
    }

    private func loadOutputIfNeeded() {
        guard let url = outputURL, outputPlayer == nil, inputPlayer != nil else { return }
        outputTask?.cancel()
        outputGeneration += 1
        let generation = outputGeneration
        let asset = AVURLAsset(url: url)
        outputTask = Task { [weak self] in
            let media = await Self.load(asset)
            guard let self, !Task.isCancelled, generation == self.outputGeneration, media.playable else { return }
            let player = self.makePlayer(asset, muted: true)
            // Park the result on the playhead, so the first switch to it shows the same moment.
            let parked = CMTime(seconds: self.playheadSeconds, preferredTimescale: 600)
            _ = await player.seek(to: parked, toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled, generation == self.outputGeneration else { return }
            self.observe(player, hooks: self.outputHooks, isInput: false)
            self.outputDuration = media.duration
            self.outputPlayer = player
            self.updateAudioRoute()
        }
    }

    private func dropOutput() {
        outputGeneration += 1
        outputTask?.cancel()
        outputTask = nil
        if presentation != .original { show(.original) }
        outputHooks.remove()
        outputPlayer?.pause()
        outputPlayer?.replaceCurrentItem(with: nil)
        outputPlayer = nil
        outputDuration = 0
    }

    private func releaseAll() {
        loadGeneration += 1
        outputGeneration += 1
        seekGeneration += 1
        for task in [loadTask, outputTask, seekTask, stepTask] { task?.cancel() }
        loadTask = nil
        outputTask = nil
        seekTask = nil
        stepTask = nil
        inputHooks.remove()
        outputHooks.remove()
        for player in [inputPlayer, outputPlayer].compactMap({ $0 }) {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        inputPlayer = nil
        outputPlayer = nil
        inputDuration = 0
        outputDuration = 0
        isPlaying = false
        presentation = .original
        lastTime = 0
        inputURL = nil
        outputURL = nil
        availability = .none
    }

    // MARK: - Observers

    private func observe(_ player: AVPlayer, hooks: Hooks, isInput: Bool) {
        guard let item = player.currentItem else { return }
        hooks.end = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self, weak player] _ in
            MainActor.assumeIsolated {
                if let self, let player { self.reachedEnd(player) }
            }
        }
        hooks.status = item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] status in
            if status == .failed { self?.itemFailed(isInput: isInput) }
        }
        if isInput {
            // The input player is the master clock of a comparison; the result is pulled back when it drifts.
            let interval = CMTime(seconds: 1.0 / 15.0, preferredTimescale: 600)
            let token = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
                MainActor.assumeIsolated { self?.correctDrift(master: time.seconds) }
            }
            hooks.clock = (player, token)
        }
    }

    private func reachedEnd(_ player: AVPlayer) {
        guard isPlaying, visiblePlayers.contains(where: { $0 === player }) else { return }
        isPlaying = false
        pauseAll()
        lastTime = playheadSeconds
    }

    private func itemFailed(isInput: Bool) {
        if isInput {
            releaseAll()
            availability = .unplayable
        } else {
            dropOutput()
            outputURL = nil
        }
    }

    private func correctDrift(master: Double) {
        guard presentation == .comparison, isPlaying, let output = outputPlayer, master.isFinite else { return }
        let drift = abs(output.currentTime().seconds - master)
        guard drift.isFinite, drift > 0.12 else { return }
        output.seek(to: CMTime(seconds: master, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: - Transport

    func togglePlayback() {
        if isPlaying { pause() } else { play() }
    }

    func play() {
        guard availability == .ready else { return }
        let players = visiblePlayers
        guard !players.isEmpty else { return }
        let start = VideoPlaybackPosition.playbackStart(playheadSeconds, duration: duration)
        isPlaying = true
        updateAudioRoute()
        if players.allSatisfy({ abs($0.currentTime().seconds - start) < 0.04 }) {
            seekGeneration += 1
            players.forEach { $0.play() }
        } else {
            move(players, to: start, thenPlay: true)
        }
    }

    /// Pauses every player. A seek that was going to resume playback no longer does.
    func pause() {
        seekGeneration += 1
        isPlaying = false
        pauseAll()
        lastTime = playheadSeconds
    }

    /// Moves every visible player to `seconds`, then keeps playing when `resume` is set.
    func seek(to seconds: Double, resume: Bool) {
        guard availability == .ready else { return }
        let target = VideoPlaybackPosition.clamped(seconds, fallback: lastTime, duration: duration)
        lastTime = target
        isPlaying = resume
        move(visiblePlayers, to: target, thenPlay: resume)
    }

    /// One frame forwards or backwards, with the playhead and picture exactly on a frame. Only while paused.
    func stepFrame(_ count: Int) {
        guard availability == .ready, !isPlaying, count != 0, let item = referencePlayer?.currentItem,
              count > 0 ? item.canStepForward : item.canStepBackward else { return }
        seekGeneration += 1
        seekTask?.cancel()
        let players = visiblePlayers
        for player in players { player.currentItem?.step(byCount: count) }
        stepTask?.cancel()
        guard players.count > 1 else { return }
        stepTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled, !self.isPlaying else { return }
            self.alignResultToOriginal()
        }
    }

    /// Switches between Original, Result and the comparison without moving the playhead or changing play state.
    func show(_ next: VideoPlaybackPresentation) {
        guard next != presentation, availability == .ready, next == .original || outputPlayer != nil else { return }
        func snapshot(_ player: AVPlayer?) -> VideoPlaybackSnapshot? {
            player.map { VideoPlaybackSnapshot(seconds: $0.currentTime().seconds, isPlaying: isPlaying) }
        }
        let transition = VideoPlaybackTransition(from: presentation, input: snapshot(inputPlayer),
                                                 output: snapshot(outputPlayer), fallbackTime: lastTime, duration: duration)
        presentation = next
        updateAudioRoute()
        let target = VideoPlaybackPosition.clamped(transition.seconds, fallback: lastTime, duration: duration)
        lastTime = target
        isPlaying = transition.resumesPlayback
        move(visiblePlayers, to: target, thenPlay: transition.resumesPlayback)
    }

    private func pauseAll() {
        [inputPlayer, outputPlayer].compactMap { $0 }.forEach { $0.pause() }
    }

    private func move(_ players: [AVPlayer], to seconds: Double, thenPlay: Bool) {
        seekGeneration += 1
        let generation = seekGeneration
        pauseAll()
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        seekTask?.cancel()
        seekTask = Task { [weak self] in
            await withTaskGroup(of: Bool.self) { group in
                for player in players {
                    group.addTask { await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) }
                }
                for await _ in group {}
            }
            guard let self, !Task.isCancelled, generation == self.seekGeneration else { return }
            self.lastTime = seconds
            if thenPlay { self.visiblePlayers.forEach { $0.play() } }
        }
    }

    /// After a frame step, a result that landed on another frame than the original is moved onto it.
    private func alignResultToOriginal() {
        guard presentation == .comparison, let input = inputPlayer, let output = outputPlayer else { return }
        let master = input.currentTime()
        guard abs(output.currentTime().seconds - master.seconds) > frameDuration / 2 else { return }
        output.seek(to: master, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func updateAudioRoute() {
        let audible: AVPlayer? = presentation == .original ? inputPlayer : (outputPlayer ?? inputPlayer)
        for player in [inputPlayer, outputPlayer].compactMap({ $0 }) { player.isMuted = player !== audible }
    }
}
