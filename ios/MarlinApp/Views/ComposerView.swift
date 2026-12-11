import AVFoundation
import MarlinCore
import PhotosUI
import SwiftUI
import UIKit

struct ComposerView: View {
    let sessionStore: SessionStore
    let onOpenModelPicker: () -> Void

    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var recorder = VoiceRecorder()
    @State private var transcribing = false
    @FocusState private var inputFocused: Bool

    private var draftBinding: Binding<String> {
        Binding(
            get: { sessionStore.currentDraft },
            set: { sessionStore.currentDraft = $0 }
        )
    }

    private var slashMatches: [MarlinFormat.SlashCommand] {
        MarlinFormat.slashMatches(sessionStore.currentDraft)
    }

    private var isRunning: Bool {
        sessionStore.selectedSession?.state == "running"
    }

    private var canSend: Bool {
        !sessionStore.currentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !sessionStore.stagedAttachments.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            if !slashMatches.isEmpty {
                slashMenu
            }

            if !sessionStore.stagedAttachments.isEmpty {
                stagedStrip
            }

            Divider().background(MarlinTheme.line)

            HStack(alignment: .bottom, spacing: 8) {
                PhotosPicker(
                    selection: $selectedPhotos,
                    maxSelectionCount: max(1, 4 - sessionStore.stagedAttachments.count),
                    matching: .images
                ) {
                    Image(systemName: "photo")
                        .font(.system(size: 18))
                        .foregroundStyle(MarlinTheme.dim)
                        .frame(width: 32, height: 34)
                }
                .disabled(sessionStore.stagedAttachments.count >= 4)
                .onChange(of: selectedPhotos) { _, items in
                    guard !items.isEmpty else { return }
                    Task {
                        for item in items {
                            if let data = try? await item.loadTransferable(type: Data.self) {
                                let prepared = Self.prepareImageData(data)
                                sessionStore.addStagedAttachment(
                                    StagedAttachment(
                                        name: "photo.jpg",
                                        mime: prepared.mime,
                                        data: prepared.data
                                    )
                                )
                            }
                        }
                        selectedPhotos = []
                    }
                }

                TextField(
                    isRunning ? "Queue follow-up or /command…" : "Message Marlin…",
                    text: draftBinding,
                    axis: .vertical
                )
                .lineLimit(1...7)
                .textFieldStyle(.plain)
                .font(.body)
                .foregroundStyle(MarlinTheme.fg)
                .focused($inputFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(MarlinTheme.panel)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(MarlinTheme.line, lineWidth: 1)
                )

                Button {
                    Task { await toggleDictation() }
                } label: {
                    if transcribing {
                        ProgressView()
                            .controlSize(.small)
                            .tint(MarlinTheme.accent)
                            .frame(width: 32, height: 34)
                    } else {
                        Image(systemName: recorder.isRecording ? "stop.circle.fill" : "mic")
                            .font(.system(size: 19))
                            .foregroundStyle(recorder.isRecording ? MarlinTheme.red : MarlinTheme.dim)
                            .frame(width: 32, height: 34)
                    }
                }
                .disabled(transcribing)
                .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Voice dictation")

                if isRunning && !canSend {
                    Button {
                        Task { await sessionStore.interrupt() }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(MarlinTheme.bg)
                            .frame(width: 34, height: 34)
                            .background(MarlinTheme.red)
                            .clipShape(Circle())
                    }
                    .accessibilityLabel("Interrupt")
                } else {
                    Menu {
                        if isRunning {
                            Button("Send Now (Interrupt)") {
                                submit(immediate: true)
                            }
                        }
                        Button("Queue / Send") {
                            submit(immediate: false)
                        }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(canSend ? MarlinTheme.bg : MarlinTheme.dim)
                            .frame(width: 34, height: 34)
                            .background(canSend ? MarlinTheme.accent : MarlinTheme.panel2)
                            .clipShape(Circle())
                    } primaryAction: {
                        submit(immediate: false)
                    }
                    .disabled(!canSend)
                    .accessibilityLabel("Send")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(MarlinTheme.bg)
        }
    }

    private var slashMenu: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(slashMatches) { cmd in
                    Button {
                        if cmd.name == "/model" {
                            sessionStore.currentDraft = ""
                            onOpenModelPicker()
                        } else if cmd.usage.isEmpty {
                            sessionStore.currentDraft = cmd.name
                            submit(immediate: false)
                        } else {
                            sessionStore.currentDraft = cmd.name + " "
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text(cmd.name + cmd.usage)
                                .font(.system(.caption, design: .monospaced).weight(.semibold))
                                .foregroundStyle(MarlinTheme.accent)
                            Spacer()
                            Text(cmd.desc)
                                .font(.caption)
                                .foregroundStyle(MarlinTheme.dim)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                    }
                    .buttonStyle(.plain)
                    Divider().background(MarlinTheme.line)
                }
            }
        }
        .frame(maxHeight: 200)
        .background(MarlinTheme.panel)
        .overlay(alignment: .top) {
            Divider().background(MarlinTheme.line)
        }
    }

    private var stagedStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(sessionStore.stagedAttachments) { item in
                    ZStack(alignment: .topTrailing) {
                        if let uiImage = UIImage(data: item.data) {
                            Image(uiImage: uiImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 58, height: 58)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        Button {
                            sessionStore.removeStagedAttachment(id: item.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(MarlinTheme.fg, MarlinTheme.bg)
                        }
                        .offset(x: 4, y: -4)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(MarlinTheme.panel)
    }

    private func submit(immediate: Bool) {
        let text = sessionStore.currentDraft
        Task {
            await sessionStore.sendPrompt(text: text, immediate: immediate)
        }
    }

    private func toggleDictation() async {
        if recorder.isRecording {
            guard let audioData = recorder.stop() else { return }
            transcribing = true
            defer { transcribing = false }
            if let text = await sessionStore.transcribe(audioData: audioData, mimeType: "audio/mp4"),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                let existing = sessionStore.currentDraft
                sessionStore.currentDraft = existing.isEmpty ? text : "\(existing) \(text)"
            }
        } else {
            await recorder.start()
        }
    }

    private static func prepareImageData(_ raw: Data) -> (data: Data, mime: String) {
        guard let image = UIImage(data: raw) else { return (raw, "image/jpeg") }
        let maxSide: CGFloat = 1600
        let size = image.size
        let scale = min(1.0, maxSide / max(size.width, size.height, 1))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        if let jpeg = resized.jpegData(compressionQuality: 0.82) {
            return (jpeg, "image/jpeg")
        }
        return (raw, "image/png")
    }
}

@MainActor
@Observable
private final class VoiceRecorder {
    private(set) var isRecording = false
    private var recorder: AVAudioRecorder?
    private var fileURL: URL?

    func start() async {
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("marlin-voice-\(UUID().uuidString).m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            ]
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.record()
            self.recorder = rec
            self.fileURL = url
            self.isRecording = true
        } catch {
            self.isRecording = false
        }
    }

    func stop() -> Data? {
        recorder?.stop()
        recorder = nil
        isRecording = false
        defer {
            if let url = fileURL {
                try? FileManager.default.removeItem(at: url)
            }
            fileURL = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        guard let url = fileURL else { return nil }
        return try? Data(contentsOf: url)
    }
}
