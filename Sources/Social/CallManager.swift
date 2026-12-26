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
    // 诊断行：ICE 状态 + 收到/发出信令计数，截图就能定位卡在哪一步
    @Published var diagText: String = ""
    private var iceStateText = "new"
    private var receivedCounts: [String: Int] = [:]
    private var iceSentCount = 0
    private var iceAddedCount = 0

    private func refreshDiag() {
        let kinds = ["ring", "offer", "answer", "ice", "end"]
            .map { "\($0)×\(receivedCounts[$0] ?? 0)" }.joined(separator: " ")
        diagText = "ICE:\(iceStateText) 收[\(kinds)] 发ICE×\(iceSentCount) 加ICE×\(iceAddedCount)"
    }

    private func resetDiag() {
        iceStateText = "new"
        receivedCounts = [:]
        iceSentCount = 0
        iceAddedCount = 0
        refreshDiag()
    }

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
    private var callGeneration = 0
    // 本通电话信令的起始时间：轮询从头拉会拉到上一通的 offer/end，
    // 不过滤的话旧 end 会把新通话直接挂掉、旧 offer 会被重复处理。
    private var signalNotBefore = Date.distantPast

    private func nextGeneration() -> Int {
        callGeneration += 1
        return callGeneration
    }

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
        signalNotBefore = Date().addingTimeInterval(-2)
        resetDiag()
        let generation = nextGeneration()
        Task {
            await requestPermissions(video: video)
            guard generation == callGeneration, state == .outgoing else { return }
            guard setupPeerConnection() else {
                statusText = "通话启动失败，点红色按钮挂断后重试"
                return
            }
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
                // 不要立刻 endCall：界面瞬间消失看起来像闪退。
                // 保留呼叫界面显示错误，用户点红色按钮退出。
                statusText = "呼叫失败：\(error.localizedDescription)"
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
            signalNotBefore = date.addingTimeInterval(-2)
            resetDiag()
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
        let generation = nextGeneration()
        Task {
            await requestPermissions(video: isVideo)
            guard generation == callGeneration, state == .connecting else { return }
            guard setupPeerConnection() else {
                statusText = "通话启动失败，点红色按钮挂断后重试"
                return
            }
            startPolling()
        }
    }

    func endCall(sendSignal: Bool) {
        callGeneration += 1
        CallRinger.shared.stop()
        incomingTimeoutTask?.cancel(); incomingTimeoutTask = nil
        if sendSignal && state != .idle && !conversationId.isEmpty {
            let conv = conversationId
            Task { try? await SocialAPI.sendSignal(conversationId: conv, kind: "end", payload: "{}") }
        }
        pollTask?.cancel(); pollTask = nil
        let audioSession = RTCAudioSession.sharedInstance()
        audioSession.lockForConfiguration()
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
        // 第一轮就带上 signalNotBefore 做服务端过滤。之前 after=nil 时按
        // created_at 升序只拉最旧的 200 条，旧信令被本地过滤后又不推进
        // lastSignalTime，每轮都拉同一批旧信令；会话历史信令超过 200 条后
        // 新的 offer/answer/ICE 永远拉不到，通话卡在接通中。
        let after = lastSignalTime ?? ISO8601DateFormatter().string(from: signalNotBefore)
        guard let signals = try? await SocialAPI.signals(conversationId: conversationId, after: after) else { return }
        for signal in signals {
            if let t = signal.created_at { lastSignalTime = t }
            if processedSignalIds.contains(signal.id) { continue }
            if let d = parseISODate(signal.created_at), d < signalNotBefore { continue }
            processedSignalIds.insert(signal.id)
            receivedCounts[signal.kind, default: 0] += 1
            refreshDiag()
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
                for c in pendingRemoteCandidates { pc.add(c) { _ in }; iceAddedCount += 1 }
                refreshDiag()
                pendingRemoteCandidates = []
                let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
                let answer = try await answerAsync(pc, constraints)
                try await setLocalAsync(pc, answer)
                try await SocialAPI.sendSignal(conversationId: conversationId, kind: "answer",
                                               payload: jsonString(["sdp": answer.sdp]))
                statusText = "接通中…"
            } catch {
                statusText = "接通失败：\(error.localizedDescription)"
            }
        case "answer":
            guard state == .outgoing, !hasRemoteDescription,
                  let pc = peerConnection, let sdp = payload["sdp"] as? String else { return }
            do {
                statusText = "接通中…"
                try await setRemoteAsync(pc, RTCSessionDescription(type: .answer, sdp: sdp))
                hasRemoteDescription = true
                for c in pendingRemoteCandidates { pc.add(c) { _ in }; iceAddedCount += 1 }
                refreshDiag()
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
                iceAddedCount += 1
                refreshDiag()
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
    @discardableResult
    private func setupPeerConnection() -> Bool {
        RTCInitializeSSL()
        let factory = RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory())
        self.factory = factory

        let config = RTCConfiguration()
        // 国内网络 STUN 直连大概率打不通（对称 NAT），加免费 TURN 中继兜底，
        // 80/443 端口不容易被运营商拦。openrelay 是公开免费服务，稳定性一般，
        // 但比没有强；以后可换自建 coturn。
        config.iceServers = [
            RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302",
                                      "stun:openrelay.metered.ca:80"]),
            RTCIceServer(urlStrings: ["turn:openrelay.metered.ca:80",
                                      "turn:openrelay.metered.ca:443",
                                      "turns:openrelay.metered.ca:443"],
                         username: "openrelayproject",
                         credential: "openrelayproject")
        ]
        config.iceTransportPolicy = .all
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: self) else { return false }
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

        // 音频配置：用 RTCAudioSessionConfiguration 一次性交给 WebRTC 管理。
        // 之前 useManualAudio=true 后手动 setActive/isAudioEnabled，
        // 真机点通话就闪退（语音视频都一样，呼叫界面一闪而过）；
        // manual audio 需要配合 CallKit 的 didActivate 回调，
        // 没接 CallKit 时不要手动启停音频单元。
        let audioSession = RTCAudioSession.sharedInstance()
        audioSession.useManualAudio = false
        let audioConfig = RTCAudioSessionConfiguration.webRTC()
        audioConfig.category = AVAudioSession.Category.playAndRecord.rawValue
        audioConfig.mode = AVAudioSession.Mode.voiceChat.rawValue
        audioConfig.categoryOptions = [.defaultToSpeaker, .allowBluetooth]
        audioSession.lockForConfiguration()
        do {
            try audioSession.setConfiguration(audioConfig, active: true)
        } catch {
            statusText = "音频启动失败：\(error.localizedDescription)"
        }
        audioSession.unlockForConfiguration()
        return true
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
            manager.iceStateText = ["new", "checking", "connected", "completed",
                                    "failed", "disconnected", "closed"][min(newState.rawValue, 6)]
            manager.refreshDiag()
            guard manager.state != .idle else { return }
            switch newState {
            case .connected, .completed:
                manager.state = .inCall
                manager.statusText = "通话中"
            case .disconnected:
                // 瞬断常见，先不挂断，等它自己恢复或变 failed
                if manager.state == .inCall { manager.statusText = "连接不稳定…" }
            case .failed, .closed:
                if manager.state == .inCall || manager.state == .connecting {
                    // 保留界面显示原因，别瞬间消失像闪退
                    manager.statusText = "连接失败，点红色按钮挂断"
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
            manager.iceSentCount += 1
            manager.refreshDiag()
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
                if !call.diagText.isEmpty {
                    Text(call.diagText)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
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
