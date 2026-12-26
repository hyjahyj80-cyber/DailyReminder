import SwiftUI
import AVFoundation
import CoreMedia
import WebRTC

enum CallState: Equatable {
    case idle, outgoing, incoming, connecting, inCall
}

@MainActor
final class CallManager: NSObject, ObservableObject {
    static let shared = CallManager()

    @Published var state: CallState = .idle
    @Published var peerName: String = ""
    @Published var isVideo: Bool = false
    @Published var statusText: String = ""
    @Published var localVideoTrack: RTCVideoTrack?
    @Published var remoteVideoTrack: RTCVideoTrack?

    private var conversationId: String = ""
    private var factory: RTCPeerConnectionFactory?
    private var peerConnection: RTCPeerConnection?
    private var capturer: RTCCameraVideoCapturer?
    private var pollTask: Task<Void, Never>?
    private var processedSignalIds: Set<String> = []
    private var lastSignalTime: String?
    private var handledRingIds: Set<String> = []
    private let launchDate = Date()
    private var pendingRemoteCandidates: [RTCIceCandidate] = []
    private var hasRemoteDescription = false
    private var incomingTimeoutTask: Task<Void, Never>?

    // MARK: 发起通话
    func startCall(conversationId: String, peerName: String, video: Bool) {
        guard state == .idle else { return }
        self.conversationId = conversationId
        self.peerName = peerName
        self.isVideo = video
        state = .outgoing
        statusText = "正在呼叫…"
        processedSignalIds = []
        lastSignalTime = nil
        Task {
            await requestPermissions(video: video)
            setupPeerConnection()
            do {
                try await SocialAPI.sendSignal(conversationId: conversationId, kind: "ring",
                                               payload: jsonString(["video": video, "fromName": SocialSession.shared.nickname]))
                guard let pc = peerConnection else { return }
                let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
                let offer = try await offerAsync(pc, constraints)
                try await setLocalAsync(pc, offer)
                try await SocialAPI.sendSignal(conversationId: conversationId, kind: "offer",
                                               payload: jsonString(["sdp": offer.sdp, "video": video]))
                statusText = "等待对方接听…"
                startPolling()
            } catch {
                statusText = "呼叫失败：\(error.localizedDescription)"
                endCall(sendSignal: true)
            }
        }
    }

    // MARK: 来电轮询（社交页每 3 秒调用）
    func pollIncoming() async {
        guard state == .idle, SocialSession.shared.isLoggedIn else { return }
        guard let rings = try? await SocialAPI.recentRings() else { return }
        for ring in rings {
            if handledRingIds.contains(ring.id) { continue }
            guard let date = parseISODate(ring.created_at),
                  date > launchDate.addingTimeInterval(-10),
                  Date().timeIntervalSince(date) < 45 else { continue }
            // 只接自己会话里的来电：查会话成员（能读到说明是成员）
            handledRingIds.insert(ring.id)
            let payload = parseJSON(ring.payload)
            conversationId = ring.conversation_id
            isVideo = payload["video"] as? Bool ?? false
            peerName = payload["fromName"] as? String ?? "好友"
            if peerName.isEmpty { peerName = "好友" }
            state = .incoming
            statusText = isVideo ? "视频来电" : "语音来电"
            processedSignalIds = []
            lastSignalTime = nil
            // 来电提醒：横幅通知 + 铃声循环 + 震动，接听/挂断/超时停止
            MessageNotifier.shared.postCallNotification(peerName: peerName, isVideo: isVideo, ringId: ring.id)
            CallRinger.shared.start()
            incomingTimeoutTask?.cancel()
            incomingTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                guard !Task.isCancelled, let self, self.state == .incoming else { return }
                self.statusText = "无人接听"
                self.endCall(sendSignal: true)
            }
            return
        }
    }

    func acceptCall() {
        guard state == .incoming else { return }
        CallRinger.shared.stop()
        incomingTimeoutTask?.cancel(); incomingTimeoutTask = nil
        state = .connecting
        statusText = "接通中…"
        Task {
            await requestPermissions(video: isVideo)
            setupPeerConnection()
            startPolling()
        }
    }

    func endCall(sendSignal: Bool) {
        CallRinger.shared.stop()
        incomingTimeoutTask?.cancel(); incomingTimeoutTask = nil
        if sendSignal && state != .idle && !conversationId.isEmpty {
            let conv = conversationId
            Task { try? await SocialAPI.sendSignal(conversationId: conv, kind: "end", payload: "{}") }
        }
        pollTask?.cancel(); pollTask = nil
        let audioSession = RTCAudioSession.sharedInstance()
        audioSession.lockForConfiguration()
        audioSession.isAudioEnabled = false
        try? audioSession.setActive(false)
        audioSession.unlockForConfiguration()
        capturer?.stopCapture()
        capturer = nil
        peerConnection?.close()
        peerConnection = nil
        factory = nil
        localVideoTrack = nil
        remoteVideoTrack = nil
        hasRemoteDescription = false
        pendingRemoteCandidates = []
        state = .idle
        statusText = ""
    }

    // MARK: 信令轮询
    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollSignalsOnce()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    private func pollSignalsOnce() async {
        guard state != .idle, !conversationId.isEmpty else { return }
        guard let signals = try? await SocialAPI.signals(conversationId: conversationId, after: lastSignalTime) else { return }
        for signal in signals {
            if processedSignalIds.contains(signal.id) { continue }
            processedSignalIds.insert(signal.id)
            if let t = signal.created_at { lastSignalTime = t }
            await handle(signal)
            if state == .idle { return }
        }
    }

    private func handle(_ signal: CallSignal) async {
        let payload = parseJSON(signal.payload)
        switch signal.kind {
        case "offer":
            guard state == .connecting, let pc = peerConnection,
                  let sdp = payload["sdp"] as? String else { return }
            do {
                let remote = RTCSessionDescription(type: .offer, sdp: sdp)
                try await setRemoteAsync(pc, remote)
                hasRemoteDescription = true
                for c in pendingRemoteCandidates { pc.add(c) { _ in } }
                pendingRemoteCandidates = []
                let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
                let answer = try await answerAsync(pc, constraints)
                try await setLocalAsync(pc, answer)
                try await SocialAPI.sendSignal(conversationId: conversationId, kind: "answer",
                                               payload: jsonString(["sdp": answer.sdp]))
            } catch {
                statusText = "接通失败：\(error.localizedDescription)"
            }
        case "answer":
            guard let pc = peerConnection, let sdp = payload["sdp"] as? String else { return }
            do {
                try await setRemoteAsync(pc, RTCSessionDescription(type: .answer, sdp: sdp))
                hasRemoteDescription = true
                for c in pendingRemoteCandidates { pc.add(c) { _ in } }
                pendingRemoteCandidates = []
            } catch {
                statusText = "接通失败：\(error.localizedDescription)"
            }
        case "ice":
            guard let pc = peerConnection,
                  let sdp = payload["sdp"] as? String else { return }
            let mid = payload["sdpMid"] as? String
            let index = Int32(payload["sdpMLineIndex"] as? Int ?? 0)
            let candidate = RTCIceCandidate(sdp: sdp, sdpMLineIndex: index, sdpMid: mid)
            if hasRemoteDescription {
                pc.add(candidate) { _ in }
            } else {
                pendingRemoteCandidates.append(candidate)
            }
        case "end":
            statusText = "对方已挂断"
            endCall(sendSignal: false)
        default:
            break
        }
    }

    // MARK: WebRTC 搭建
    private func setupPeerConnection() {
        RTCInitializeSSL()
        let factory = RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory())
        self.factory = factory

        let config = RTCConfiguration()
        config.iceServers = [RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302"])]
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: self) else { return }
        peerConnection = pc

        let audioSource = factory.audioSource(with: constraints)
        let audioTrack = factory.audioTrack(with: audioSource, trackId: "audio0")
        pc.add(audioTrack, streamIds: ["stream0"])

        if isVideo {
            let videoSource = factory.videoSource()
            let videoTrack = factory.videoTrack(with: videoSource, trackId: "video0")
            localVideoTrack = videoTrack
            pc.add(videoTrack, streamIds: ["stream0"])
            let capturer = RTCCameraVideoCapturer(delegate: videoSource)
            self.capturer = capturer
            // 没摄像头权限就别启动采集（真机上会崩/黑屏），只发音频
            if AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
               let device = RTCCameraVideoCapturer.captureDevices()
                .first(where: { $0.position == .front }) ?? RTCCameraVideoCapturer.captureDevices().first {
                // 选最接近 1280x720 的格式；.last 是最高分辨率（4K），
                // 帧率/编码压力大，真机上容易直接闪退
                let formats = RTCCameraVideoCapturer.supportedFormats(for: device)
                let format = formats.min(by: {
                    let a = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                    let b = CMVideoFormatDescriptionGetDimensions($1.formatDescription)
                    return abs(Int(a.width) - 1280) < abs(Int(b.width) - 1280)
                }) ?? formats.first
                if let format {
                    let maxFps = format.videoSupportedFrameRateRanges.first?.maxFrameRate ?? 30
                    let fps = Int(min(maxFps, 30))
                    capturer.startCapture(with: device, format: format, fps: max(fps, 1)) { _ in }
                }
            }
        }

        // 手动音频：不打开 useManualAudio/isAudioEnabled，WebRTC 的音频单元
        // 可能不启动，表现为接通了但听不到也说不了。
        // category/mode/options 必须一次设置，分开 setMode 会把配置冲掉/报错被吞。
        let audioSession = RTCAudioSession.sharedInstance()
        audioSession.useManualAudio = true
        audioSession.lockForConfiguration()
        do {
            try audioSession.setCategory(.playAndRecord, mode: .voiceChat,
                                         options: [.defaultToSpeaker, .allowBluetooth, .duckOthers])
            try audioSession.setActive(true)
            try audioSession.overrideOutputAudioPort(.speaker)
        } catch {
            statusText = "音频启动失败：\(error.localizedDescription)"
        }
        audioSession.isAudioEnabled = true
        audioSession.unlockForConfiguration()
    }

    private func requestPermissions(video: Bool) async {
        _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            AVAudioSession.sharedInstance().requestRecordPermission { cont.resume(returning: $0) }
        }
        if video {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
    }

    private func jsonString(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    private func parseJSON(_ text: String) -> [String: Any] {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }
    // MARK: WebRTC completion 包装（避免 async 接口版本差异）
    private func offerAsync(_ pc: RTCPeerConnection, _ c: RTCMediaConstraints) async throws -> RTCSessionDescription {
        try await withCheckedThrowingContinuation { cont in
            pc.offer(for: c) { sdp, error in
                if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: error ?? SocialError.message("生成 offer 失败")) }
            }
        }
    }
    private func answerAsync(_ pc: RTCPeerConnection, _ c: RTCMediaConstraints) async throws -> RTCSessionDescription {
        try await withCheckedThrowingContinuation { cont in
            pc.answer(for: c) { sdp, error in
                if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: error ?? SocialError.message("生成 answer 失败")) }
            }
        }
    }
    private func setLocalAsync(_ pc: RTCPeerConnection, _ sdp: RTCSessionDescription) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(sdp) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }
    private func setRemoteAsync(_ pc: RTCPeerConnection, _ sdp: RTCSessionDescription) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(sdp) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }
}

extension CallManager: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        let track = stream.videoTracks.first
        Task { @MainActor in
            if let track { CallManager.shared.remoteVideoTrack = track }
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        Task { @MainActor in
            let manager = CallManager.shared
            switch newState {
            case .connected, .completed:
                manager.state = .inCall
                manager.statusText = "通话中"
            case .disconnected, .failed, .closed:
                if manager.state == .inCall || manager.state == .connecting {
                    manager.statusText = "连接断开"
                    manager.endCall(sendSignal: false)
                }
            default:
                break
            }
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let payload: [String: Any] = [
            "sdp": candidate.sdp,
            "sdpMid": candidate.sdpMid ?? "",
            "sdpMLineIndex": Int(candidate.sdpMLineIndex)
        ]
        Task { @MainActor in
            let manager = CallManager.shared
            guard manager.state != .idle else { return }
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
            let text = String(data: data, encoding: .utf8) ?? "{}"
            try? await SocialAPI.sendSignal(conversationId: manager.conversationId, kind: "ice", payload: text)
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver,
                                    streams mediaStreams: [RTCMediaStream]) {
        if let track = rtpReceiver.track as? RTCVideoTrack {
            Task { @MainActor in CallManager.shared.remoteVideoTrack = track }
        }
    }
}

// MARK: 通话界面
struct CallView: View {
    @ObservedObject private var call = CallManager.shared

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if call.isVideo, let remote = call.remoteVideoTrack {
                RTCVideoView(track: remote).ignoresSafeArea()
            }
            VStack {
                Spacer()
                if !call.isVideo || call.remoteVideoTrack == nil {
                    Image(systemName: "person.circle.fill")
                        .font(.system(size: 90)).foregroundStyle(.gray)
                    Text(call.peerName).font(.title2).foregroundStyle(.white)
                }
                Text(call.statusText).foregroundStyle(.white.opacity(0.8))
                Spacer()
                HStack(spacing: 50) {
                    if call.state == .incoming {
                        Button {
                            call.acceptCall()
                        } label: {
                            Image(systemName: "phone.fill")
                                .font(.system(size: 28)).foregroundStyle(.white)
                                .frame(width: 68, height: 68)
                                .background(Color.green, in: Circle())
                        }
                    }
                    Button {
                        call.endCall(sendSignal: true)
                    } label: {
                        Image(systemName: "phone.down.fill")
                            .font(.system(size: 28)).foregroundStyle(.white)
                            .frame(width: 68, height: 68)
                            .background(Color.red, in: Circle())
                    }
                }
                .padding(.bottom, 50)
            }
            if call.isVideo, let local = call.localVideoTrack {
                VStack {
                    HStack {
                        Spacer()
                        RTCVideoView(track: local, mirror: true)
                            .frame(width: 110, height: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .padding()
                    }
                    Spacer()
                }
            }
        }
    }
}

struct RTCVideoView: UIViewRepresentable {
    let track: RTCVideoTrack
    var mirror: Bool = false

    // WebRTC 125 里没有 EAGL 版视频视图（链接错误），用 RTCMTLVideoView；
    // Coordinator 管 renderer 的 add/remove，dismantle 时 detach 防闪退。
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView(frame: .zero)
        view.videoContentMode = .scaleAspectFill
        if mirror { view.transform = CGAffineTransform(scaleX: -1, y: 1) }
        context.coordinator.attach(track: track, to: view)
        return view
    }

    func updateUIView(_ uiView: RTCMTLVideoView, context: Context) {
        if mirror { uiView.transform = CGAffineTransform(scaleX: -1, y: 1) }
        context.coordinator.attach(track: track, to: uiView)
    }

    static func dismantleUIView(_ uiView: RTCMTLVideoView, coordinator: Coordinator) {
        coordinator.detach(from: uiView)
    }

    final class Coordinator {
        private var currentTrack: RTCVideoTrack?

        func attach(track: RTCVideoTrack, to view: RTCMTLVideoView) {
            guard currentTrack !== track else { return }
            currentTrack?.remove(view)
            currentTrack = track
            track.add(view)
        }

        func detach(from view: RTCMTLVideoView) {
            currentTrack?.remove(view)
            currentTrack = nil
        }
    }
}
