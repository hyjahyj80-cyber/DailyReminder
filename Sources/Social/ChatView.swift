import SwiftUI
import UIKit
import AVFoundation

struct ChatView: View {
    let conversation: Conversation
    let title: String
    let peerName: String
    @State private var messages: [ChatMessage] = []
    @State private var profilesById: [String: Profile] = [:]
    @State private var input = ""
    @State private var error: String?
    @StateObject private var recorder = SocialVoiceRecorder()
    @State private var playingId: String?
    private var player = AudioPlayerBox()
    private var me: String { SocialSession.shared.userId ?? "" }

    init(conversation: Conversation, title: String, peerName: String) {
        self.conversation = conversation
        self.title = title
        self.peerName = peerName
    }

    var body: some View {
        ZStack {
            AppBackgroundView()
            VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(messages) { msg in
                            messageRow(msg).id(msg.id)
                        }
                    }
                    .padding()
                }
                .onChange(of: messages.count) { _ in
                    if let last = messages.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red).padding(.horizontal)
            }
            Divider()
            HStack(spacing: 10) {
                Button {
                    // 按住录音，松开发送
                } label: {
                    Image(systemName: recorder.isRecording ? "stop.circle.fill" : "mic.circle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(recorder.isRecording ? .red : .blue)
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            if !recorder.isRecording { recorder.start() }
                        }
                        .onEnded { _ in
                            if recorder.isRecording {
                                Task { await finishRecording() }
                            }
                        }
                )
                Text(recorder.isRecording ? "录音中 \(Int(recorder.elapsed))秒，松开发送" : "按住麦克风说话")
                    .font(.footnote).foregroundStyle(.secondary)
                TextField("发消息", text: $input, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                Button("发送") { Task { await send() } }
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            if conversation.type == "direct" {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button {
                        CallManager.shared.startCall(conversationId: conversation.id, peerName: peerName, video: false)
                    } label: { Image(systemName: "phone.fill") }
                    Button {
                        CallManager.shared.startCall(conversationId: conversation.id, peerName: peerName, video: true)
                    } label: { Image(systemName: "video.fill") }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ msg: ChatMessage) -> some View {
        let mine = msg.sender == me
        HStack(alignment: .top) {
            if mine { Spacer(minLength: 50) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 2) {
                if conversation.type == "group" && !mine {
                    Text(profilesById[msg.sender]?.displayName ?? "")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if msg.kind == "voice" {
                    Button {
                        if let urlText = msg.audio_url, let url = URL(string: urlText) {
                            playingId = msg.id
                            player.play(url: url)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: playingId == msg.id ? "speaker.wave.3.fill" : "speaker.wave.2.fill")
                            Text("\(Int(msg.duration ?? 0))″")
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(mine ? Color.green.opacity(0.85) : Color.gray.opacity(0.45),
                                    in: RoundedRectangle(cornerRadius: 16))
                        .foregroundStyle(mine ? .white : .primary)
                    }
                } else {
                    Text(msg.body ?? "")
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(mine ? Color.green.opacity(0.85) : Color.gray.opacity(0.45),
                                    in: RoundedRectangle(cornerRadius: 16))
                        .foregroundStyle(mine ? .white : .primary)
                }
                Text(socialTimeText(msg.created_at)).font(.caption2).foregroundStyle(.secondary)
            }
            if !mine { Spacer(minLength: 50) }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    private func load() async {
        do {
            messages = try await SocialAPI.messages(conversationId: conversation.id)
            let ids = Array(Set(messages.map { $0.sender }))
            if !ids.isEmpty {
                for p in try await SocialAPI.profiles(ids: ids) { profilesById[p.id] = p }
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func send() async {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        input = ""
        do {
            try await SocialAPI.sendText(conversationId: conversation.id, body: text)
            await load()
        } catch { self.error = error.localizedDescription }
    }

    private func finishRecording() async {
        guard let (url, duration) = recorder.stop() else { return }
        guard duration >= 0.5 else { error = "太短了，按住多说一会儿"; return }
        do {
            try await SocialAPI.sendVoice(conversationId: conversation.id, fileURL: url, duration: duration)
            await load()
        } catch { self.error = error.localizedDescription }
    }
}

@MainActor
final class SocialVoiceRecorder: ObservableObject {
    @Published var isRecording = false
    @Published var elapsed: Double = 0
    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    private var startDate: Date?
    private var timer: Timer?

    func start() {
        let session = AVAudioSession.sharedInstance()
        session.requestRecordPermission { [weak self] granted in
            guard granted else { return }
            DispatchQueue.main.async { self?.begin() }
        }
    }

    private func begin() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try? session.setActive(true)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
        guard let rec = try? AVAudioRecorder(url: url, settings: settings) else { return }
        rec.record(forDuration: 60)
        recorder = rec
        fileURL = url
        startDate = Date()
        elapsed = 0
        isRecording = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.startDate else { return }
                self.elapsed = Date().timeIntervalSince(start)
            }
        }
    }

    func stop() -> (URL, Double)? {
        timer?.invalidate(); timer = nil
        let duration = startDate.map { Date().timeIntervalSince($0) } ?? 0
        recorder?.stop()
        recorder = nil
        isRecording = false
        guard let fileURL else { return nil }
        return (fileURL, duration)
    }
}

final class AudioPlayerBox {
    private var player: AVPlayer?
    func play(url: URL) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        player = AVPlayer(url: url)
        player?.play()
    }
}
