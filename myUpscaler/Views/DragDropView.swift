import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers

struct DragDropView: View {
    @StateObject private var state: EditorState
    @StateObject private var player = VideoPlayerModel()
    @State private var invalidInput = false
    @State private var previewMode: PreviewMode = .player
    @FocusState private var previewFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState
    @Binding var externalInputPath: String
    let settings: UpscaleSettings?
    let chooseInput: (() -> Void)?
    let canImport: () -> Bool
    var isProcessingFullUpscale: Bool = false
    var onFrameDoubleTap: ((NSImage?) -> Void)? = nil
    var onEditorStateAvailable: ((EditorState) -> Void)? = nil  // Callback to provide EditorState to parent
    /// The exported video, once an export has finished; it makes Result and the comparison available.
    var resultPath: String? = nil
    var onPlayerShownChange: ((Bool) -> Void)? = nil

    init(externalInputPath: Binding<String>, settings: UpscaleSettings? = nil, chooseInput: (() -> Void)? = nil, canImport: @escaping () -> Bool = { true }, isProcessingFullUpscale: Bool = false, onFrameDoubleTap: ((NSImage?) -> Void)? = nil, onEditorStateAvailable: ((EditorState) -> Void)? = nil, resultPath: String? = nil, onPlayerShownChange: ((Bool) -> Void)? = nil) {
        self._externalInputPath = externalInputPath
        self.settings = settings
        self.chooseInput = chooseInput
        self.canImport = canImport
        self.isProcessingFullUpscale = isProcessingFullUpscale
        self.onFrameDoubleTap = onFrameDoubleTap
        self.onEditorStateAvailable = onEditorStateAvailable
        self.resultPath = resultPath
        self.onPlayerShownChange = onPlayerShownChange
        _state = StateObject(wrappedValue: EditorState(settings: settings))
    }

    var body: some View {
        Group {
            if externalInputPath.isEmpty {
                ImportVideoView(isHovered: state.isHovered, chooseInput: chooseInput)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    previewHeader
                    HStack(alignment: .center, spacing: 12) {
                        previewArea
                    }
                    .disabled(isProcessingFullUpscale)
                    if !state.timelineFrames.isEmpty {
                        Divider()
                        TimelineView(state: state)
                            .frame(height: 82)
                            .disabled(isProcessingFullUpscale)
                    }
                }
                .padding(16)
                .focusable(showsPlayer)
                .focused($previewFocused)
                .focusEffectDisabled()
                .onKeyPress(.space) { playerKey { player.togglePlayback() } }
                .onKeyPress(.leftArrow) { playerKey { player.stepFrame(-1) } }
                .onKeyPress(.rightArrow) { playerKey { player.stepFrame(1) } }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDrop(of: [UTType.fileURL], isTargeted: $state.isHovered) { providers in
            guard canImport(), !isProcessingFullUpscale, let provider = providers.first else { return false }
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    DispatchQueue.main.async {
                        guard self.canImport() else { return }
                        guard VideoInput.acceptsSelection(url) else { self.invalidInput = true; return }
                        self.externalInputPath = url.path
                    }
                } else if let url = item as? URL {
                    DispatchQueue.main.async {
                        guard self.canImport() else { return }
                        guard VideoInput.acceptsSelection(url) else { self.invalidInput = true; return }
                        self.externalInputPath = url.path
                    }
                }
            }
            return true
        }
        .alert("Video input required", isPresented: $invalidInput) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(VideoInput.message)
        }
        .onChange(of: externalInputPath) { _, newPath in

            if state.filePath != newPath {
                state.filePath = newPath
            }
            syncPlayerInput(newPath)
        }
        .onChange(of: resultPath) { _, _ in syncPlayerResult() }
        .onChange(of: state.filePath) { _, newPath in

            if externalInputPath != newPath {
                externalInputPath = newPath
            }
        }
        .onChange(of: isProcessingFullUpscale) { _, isProcessing in
            state.setProcessingFullUpscale(isProcessing)
            if isProcessing { player.pause() }
        }
        .onChange(of: previewMode) { _, mode in
            guard mode == .filter else { return }
            // The filter preview continues at the frame the player stopped on.
            let seconds = player.playheadSeconds
            player.pause()
            if player.availability == .ready { showFilterFrame(at: seconds) }
        }
        .onChange(of: showsPlayer) { _, shown in
            onPlayerShownChange?(shown)
            if shown {
                // The view becomes focusable in this same update, so focus moves on the next turn.
                DispatchQueue.main.async { claimPreviewFocus() }
            } else {
                player.pause()
            }
        }
        .onChange(of: state.selectedFrameIndex) { _, index in
            // Choosing a frame in the strip moves the player there.
            guard showsPlayer, state.timelineFrameTimes.indices.contains(index) else { return }
            player.seek(to: state.timelineFrameTimes[index], resume: false)
        }
        .onAppear {
            if state.filePath != externalInputPath { state.filePath = externalInputPath }
            state.setProcessingFullUpscale(isProcessingFullUpscale)
            onEditorStateAvailable?(state)
            syncPlayerInput(externalInputPath)
            syncPlayerResult()
        }
        .onDisappear { player.teardown() }
        .onChange(of: controlActiveState) { _, state in
            if state == .key { claimPreviewFocus() }
        }
    }

    /// Space and the arrow keys need the preview focused. A text field that already has the focus keeps it.
    private func claimPreviewFocus() {
        guard showsPlayer, !(NSApp.keyWindow?.firstResponder is NSText) else { return }
        previewFocused = true
    }

    // MARK: - Preview

    private var showsPlayer: Bool { previewMode == .player && player.availability == .ready }

    /// The mode switch, or a note when the video cannot be played here and only the filter preview is left.
    @ViewBuilder private var previewHeader: some View {
        switch player.availability {
        case .ready: PreviewModeBar(mode: $previewMode, model: player)
        case .unplayable:
            Text("This video can't be played in the app. The approximate filter preview is shown.")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .none, .loading: EmptyView()
        }
    }

    @ViewBuilder private var previewArea: some View {
        if showsPlayer {
            VideoPlayerPane(model: player)
                .frame(minWidth: 160, maxWidth: .infinity, minHeight: 80, maxHeight: .infinity)
                .simultaneousGesture(TapGesture().onEnded { previewFocused = true })
                .layoutPriority(1)
        } else if previewMode == .player && player.availability == .loading {
            ProgressView().controlSize(.small)
                .frame(minWidth: 160, maxWidth: .infinity, minHeight: 80, maxHeight: .infinity)
                .background(Color.black)
                .layoutPriority(1)
        } else {
            filterPreview
        }
    }

    private var filterPreview: some View {
        ZStack {
            if let image = state.thumbnailImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .onTapGesture(count: 2) { onFrameDoubleTap?(image) }
                    .accessibilityLabel("Adjusted video preview")
            } else {
                Text("The preview will appear here when available.")
                    .foregroundStyle(Color(white: 0.7))
                    .padding()
            }
        }
        .frame(minWidth: 160, maxWidth: .infinity, minHeight: 80, maxHeight: .infinity)
        .background(Color(white: 0.11))
        .layoutPriority(1)
    }

    /// Space, Left and Right act on the player only while it is on screen and no export is running.
    private func playerKey(_ action: () -> Void) -> KeyPress.Result {
        guard showsPlayer, !isProcessingFullUpscale else { return .ignored }
        action()
        return .handled
    }

    private func syncPlayerInput(_ path: String) {
        let url = URL(fileURLWithPath: path)
        player.setInput(!path.isEmpty && VideoInput.isVideo(url) ? url : nil)
    }

    private func syncPlayerResult() {
        player.setOutput(resultPath.map { URL(fileURLWithPath: $0) })
    }

    private func showFilterFrame(at seconds: Double) {
        if let index = VideoPlaybackPosition.nearestIndex(of: seconds, in: state.timelineFrameTimes) {
            state.selectedFrameIndex = index
        }
        state.loadFullResolutionFrame(at: seconds)
    }
}
