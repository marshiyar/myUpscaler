import SwiftUI
import AVFoundation

/// What the preview area shows for a video: the player, or the approximate filter preview of one frame.
enum PreviewMode: String, CaseIterable, Identifiable {
    case player = "Player", filter = "Filter preview"
    var id: String { rawValue }
}

/// The player: the picture (the original, the result, or both), and the transport controls under it.
struct VideoPlayerPane: View {
    @ObservedObject var model: VideoPlayerModel
    @State private var wipePosition = 0.5
    @State private var wipeDragStart: Double?

    var body: some View {
        VStack(spacing: 8) {
            stage
            if let reference = model.referencePlayer {
                VideoTransportControls(player: reference, duration: model.duration, isPlaying: model.isPlaying,
                                       togglePlayback: model.togglePlayback, pausePlayback: model.pause,
                                       seek: { model.seek(to: $0, resume: $1) }, step: model.stepFrame)
            }
        }
    }

    private var stage: some View {
        ZStack {
            Color.black
            picture
            // Side by side, the second pane's AppKit view would draw over a centred badge.
            if !model.isPlaying && !(model.presentation == .comparison && model.comparisonLayout != .wipe) {
                Image(systemName: "play.fill")
                    .font(.title)
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(.black.opacity(0.45), in: Circle())
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { model.togglePlayback() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Video player")
    }

    @ViewBuilder private var picture: some View {
        switch model.presentation {
        case .original:
            single(model.inputPlayer, tag: model.hasResult ? "Original" : nil)
        case .result:
            single(model.outputPlayer, tag: "Result")
        case .comparison:
            if let input = model.inputPlayer, let output = model.outputPlayer {
                if model.comparisonLayout == .wipe {
                    wipe(input: input, output: output)
                } else {
                    HStack(spacing: 6) {
                        single(input, tag: "Original")
                        single(output, tag: "Result")
                    }
                }
            }
        }
    }

    @ViewBuilder private func single(_ player: AVPlayer?, tag: String?) -> some View {
        if let player {
            VideoPlayerSurface(player: player)
                .aspectRatio(model.aspectRatio, contentMode: .fit)
                .overlay(alignment: .topLeading) { if let tag { Tag(text: tag) } }
        }
    }

    /// The original on the left of the divider, the result on the right; the handle moves the divider.
    private func wipe(input: AVPlayer, output: AVPlayer) -> some View {
        ZStack {
            VideoPlayerSurface(player: output)
            GeometryReader { geometry in
                let width = max(1, geometry.size.width)
                let x = width * min(max(wipePosition, 0), 1)
                ZStack(alignment: .leading) {
                    VideoPlayerSurface(player: input)
                        .clipShape(WipeClip(edge: x))
                    Rectangle()
                        .fill(.white)
                        .frame(width: 2)
                        .shadow(color: .black.opacity(0.5), radius: 1)
                        .position(x: x, y: geometry.size.height / 2)
                    Image(systemName: "arrow.left.and.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.black)
                        .frame(width: 30, height: 30)
                        .background(.white, in: Circle())
                        .shadow(color: .black.opacity(0.4), radius: 2)
                        .position(x: x, y: geometry.size.height / 2)
                        .gesture(DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                let start = wipeDragStart ?? wipePosition
                                wipeDragStart = start
                                wipePosition = min(max(start + value.translation.width / width, 0), 1)
                            }
                            .onEnded { _ in wipeDragStart = nil })
                        .onTapGesture {}
                        .accessibilityLabel("Comparison divider")
                        .accessibilityValue("\(Int((wipePosition * 100).rounded())) percent")
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: wipePosition = min(1, wipePosition + 0.05)
                            case .decrement: wipePosition = max(0, wipePosition - 0.05)
                            @unknown default: break
                            }
                        }
                }
                .overlay(alignment: .topLeading) { Tag(text: "Original") }
                .overlay(alignment: .topTrailing) { Tag(text: "Result") }
            }
        }
        .aspectRatio(model.aspectRatio, contentMode: .fit)
    }

    /// The part of the picture left of `edge`.
    private nonisolated struct WipeClip: Shape {
        var edge: CGFloat
        var animatableData: CGFloat {
            get { edge }
            set { edge = newValue }
        }
        func path(in rect: CGRect) -> Path {
            Path(CGRect(x: rect.minX, y: rect.minY, width: max(0, min(edge, rect.width)), height: rect.height))
        }
    }

    private struct Tag: View {
        let text: String
        var body: some View {
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(6)
                .allowsHitTesting(false)
        }
    }
}

/// Player or filter preview, and, once an export has produced a file, which picture the player shows.
struct PreviewModeBar: View {
    @Binding var mode: PreviewMode
    @ObservedObject var model: VideoPlayerModel

    private enum Choice: String, CaseIterable, Identifiable {
        case original = "Original", result = "Result", sideBySide = "Side by side", wipe = "Wipe"
        var id: String { rawValue }
    }

    private var choice: Binding<Choice> {
        Binding(get: {
            switch model.presentation {
            case .original: .original
            case .result: .result
            case .comparison: model.comparisonLayout == .wipe ? .wipe : .sideBySide
            }
        }, set: { next in
            switch next {
            case .original: model.show(.original)
            case .result: model.show(.result)
            case .sideBySide:
                model.comparisonLayout = .sideBySide
                model.show(.comparison)
            case .wipe:
                model.comparisonLayout = .wipe
                model.show(.comparison)
            }
        })
    }

    private var modePicker: some View {
        Picker("Preview", selection: $mode) {
            ForEach(PreviewMode.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("The player shows the video as it plays; the filter preview shows one frame with the current adjustments")
    }

    private var choicePicker: some View {
        Picker("Show", selection: choice) {
            ForEach(Choice.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel("Original, result or comparison")
    }

    var body: some View {
        let showsChoice = mode == .player && model.hasResult
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                modePicker
                Spacer(minLength: 8)
                if showsChoice { choicePicker }
            }
            VStack(alignment: .leading, spacing: 6) {
                modePicker
                if showsChoice { choicePicker }
            }
        }
    }
}
