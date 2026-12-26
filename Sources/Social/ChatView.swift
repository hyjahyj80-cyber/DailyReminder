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
                // 不要用 Button 包按住手势：Button 的按下会和 DragGesture 冲突，
                // 真机上 onChanged/onEnded 经常不触发。用纯 Image + DragGesture。
                Image(systemName: recorder.isRecording ? "stop.circle.fill" : "mic.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(recorder.isRecording ? .red : .blue)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                if !recorder.isRecording && !recorder.isStarting {
                                    recorder.start { msg in error = msg }
                                }
                            }
                            .onEnded { _ in
                                Task { await finishRecording() }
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
        .onAppear {
            // 正在看这个聊天：新消息不弹提醒（切 tab/返回会走 onDisappear）
            MessageNotifier.shared.activeConversationId = conversation.id
        }
        .onDisappear {
            if MessageNotifier.shared.activeConversationId == conversation.id {
                MessageNotifier.shared.activeConversationId = nil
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
                        // audio_url 存的是 storage 路径，播放前先签临时链接
                        if let audioRef = msg.audio_url {
                            playingId = msg.id
                            Task {
                                do {
                                    let url = try await SocialAPI.voicePlaybackURL(audioRef: audioRef)
                                    player.play(url: url)
                                } catch {
                                    playingId = nil
                                    error = "语音打不开：\(error.localizedDescription)"
                                }
                            }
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
        guard let (url, duration) = recorder.stop() else {
            if error == nil { error = "没录上，按住麦克风说话，松开发送" }
            return
        }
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
    @Published var isStarting = false
    @Published var elapsed: Double = 0
    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    private var startDate: Date?
    private var timer: Timer?
    private var stopRequested = false
    private var onError: ((String) -> Void)?

    func start(onError: @escaping (String) -> Void) {
        guard !isRecording, !isStarting else { return }
        self.onError = onError
        stopRequested = false
        let session = AVAudioSession.sharedInstance()
        if session.recordPermission == .granted {
            begin()   // 已授权同步开始，避免松手时还没开始录
        } else {
            isStarting = true
            session.requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isStarting = false
                    if granted {
                        if !self.stopRequested { self.begin() }
                    } else {
                        self.onError?("没给麦克风权限，去设置里打开")
                    }
                }
            }
        }
    }

    private func begin() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
        } catch {
            onError?("录音启动失败：\(error.localizedDescription)")
            return
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
        do {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.prepareToRecord()
            guard rec.record(forDuration: 60) else {
                onError?("录音启动失败，再试一次")
                return
            }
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
        } catch {
            onError?("录音启动失败：\(error.localizedDescription)")
        }
    }

    func stop() -> (URL, Double)? {
        stopRequested = true
        timer?.invalidate(); timer = nil
        let duration = startDate.map { Date().timeIntervalSince($0) } ?? 0
        recorder?.stop()
        recorder = nil
        isRecording = false
        isStarting = false
        startDate = nil
        guard let fileURL else { return nil }
        self.fileURL = nil
        // 文件太小说明没录到声音
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
        guard size > 1024 else { return nil }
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
