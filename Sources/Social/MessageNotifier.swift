import Foundation
import UIKit
import UserNotifications
import AVFoundation
import AudioToolbox

/// 消息提醒：App 层每 5 秒轮询一次新消息（文字/语音），
/// 不在该聊天页时发本地通知（横幅）+ 提示音。
/// 去重靠两层：持久化的已提醒消息 ID 集合 + created_at 水位。
/// 首次（该账号第一次）只记录水位，不提醒旧消息；
/// 之后启动只提醒水位之后的新消息（包括关着 App 期间收到的，打开时提醒）。
/// 注意：自签 App 没有远程推送，App 被杀掉/后台太久轮询会停，
/// 提醒只在 App 运行中（或刚切后台）有效。
@MainActor
final class MessageNotifier {
    static let shared = MessageNotifier()

    /// 当前正在看的聊天会话（ChatView onAppear/onDisappear 维护）
    var activeConversationId: String?
    /// App 是否在前台（DailyReminderApp 用 scenePhase 维护）
    var isAppActive = true

    private var pollTask: Task<Void, Never>?
    private var isPolling = false
    private let defaults = UserDefaults.standard

    private let seenKey = "social.notify.seenIds"
    private let watermarkKey = "social.notify.watermark"
    private let baselineUserKey = "social.notify.baselineUserId"

    private var seenIds: [String] {
        get { defaults.stringArray(forKey: seenKey) ?? [] }
        set { defaults.set(Array(newValue.suffix(1000)), forKey: seenKey) }
    }

    func start() {
        guard pollTask == nil else { return }
        Task { await ensureNotificationPermission() }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// 复用每日提醒的通知权限；还没问过就请求一次。
    private func ensureNotificationPermission() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    private func pollOnce() async {
        guard !isPolling, SocialSession.shared.isLoggedIn,
              let me = SocialSession.shared.userId, !me.isEmpty else { return }
        isPolling = true
        defer { isPolling = false }

        // 换账号登录：清掉旧水位/已提醒记录，重新建基线，避免串号提醒
        if defaults.string(forKey: baselineUserKey) != me {
            defaults.set(me, forKey: baselineUserKey)
            defaults.removeObject(forKey: watermarkKey)
            seenIds = []
        }

        do {
            guard let watermark = defaults.string(forKey: watermarkKey) else {
                // 首次：只记水位（最新一条别人消息的时间），旧消息不提醒
                if let latest = try await SocialAPI.latestIncomingMessage(),
                   let created = latest.created_at {
                    defaults.set(Self.watermarkText(created), forKey: watermarkKey)
                    seenIds = [latest.id]
                } else {
                    // 还没有任何消息：水位设为现在，之后来的都算新消息
                    defaults.set(Self.watermarkText(Date()), forKey: watermarkKey)
                }
                return
            }

            let fresh = try await SocialAPI.newIncomingMessages(since: watermark)
            guard !fresh.isEmpty else { return }

            var seen = seenIds
            let seenSet = Set(seen)
            // 先全部标记已处理再提醒，轮询重叠/失败重试都不会重复提醒同一条
            let toNotify = fresh.filter { !seenSet.contains($0.id) }
            seen.append(contentsOf: fresh.map { $0.id })
            seenIds = seen
            if let last = fresh.last?.created_at {
                defaults.set(Self.watermarkText(last), forKey: watermarkKey)
            }
            guard !toNotify.isEmpty else { return }

            // 发件人昵称 + 群聊标题（只在有新消息时才多查这两下）
            let senderIds = Array(Set(toNotify.map { $0.sender }))
            var profilesById: [String: Profile] = [:]
            for p in (try? await SocialAPI.profiles(ids: senderIds)) ?? [] {
                profilesById[p.id] = p
            }
            var conversationsById: [String: Conversation] = [:]
            if let (convs, _) = try? await SocialAPI.myConversations() {
                for c in convs { conversationsById[c.id] = c }
            }

            var playedSound = false
            for msg in toNotify {
                // 正在看这个聊天且 App 在前台：消息已经在眼前，不提醒
                if isAppActive, msg.conversation_id == activeConversationId { continue }
                let senderName = profilesById[msg.sender]?.displayName ?? "好友"
                let conv = conversationsById[msg.conversation_id]
                let isGroup = conv?.type == "group"
                let contentText = msg.kind == "voice" ? "[语音消息]" : (msg.body ?? "")
                let title = isGroup ? (conv?.title.isEmpty == false ? conv!.title : "群聊") : senderName
                let body = isGroup ? "\(senderName)：\(contentText)" : contentText
                postNotification(identifier: "social-msg-\(msg.id)",
                                 title: title, body: body,
                                 threadId: msg.conversation_id)
                playedSound = true
            }
            // 一批新消息只响一声；通话中不响（横幅照常）
            if playedSound, CallManager.shared.state == .idle {
                AudioServicesPlaySystemSound(1007) // 系统短信提示音
            }
        } catch {
            // 轮询失败静默（网络/token 刷新由 SocialAPI 内部处理），下一轮再试
        }
    }

    /// 来电通知（语音/视频）：横幅 + 声音，铃声循环由 CallRinger 负责。
    func postCallNotification(peerName: String, isVideo: Bool, ringId: String) {
        postNotification(identifier: "social-call-\(ringId)",
                         title: peerName,
                         body: isVideo ? "视频来电" : "语音来电",
                         threadId: "social-call")
    }

    private func postNotification(identifier: String, title: String, body: String, threadId: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        // App 在后台时靠这个声音；前台时 delegate 去掉通知自带声音，
        // 改由我们自己播提示音/铃声，避免双响。
        content.sound = .default
        content.threadIdentifier = threadId
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// 水位统一存成 UTC 的 ...Z 格式，拼进 PostgREST 查询不用转义 + 号。
    private static func watermarkText(_ iso: String) -> String {
        if let date = parseISODate(iso) { return watermarkText(date) }
        return iso
    }

    private static func watermarkText(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return fmt.string(from: date)
    }
}

/// 来电铃声：代码生成双音铃声 WAV 循环播放 + 震动，
/// 接听/挂断/超时时 stop()。不依赖包内音频文件。
@MainActor
final class CallRinger {
    static let shared = CallRinger()

    private var player: AVAudioPlayer?
    private var vibrateTimer: Timer?

    func start() {
        guard player == nil else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            // .playback 不受静音键影响，来电能听见；接听时 CallManager
            // 会把会话切到 playAndRecord，stop() 在那之前调用。
            try session.setCategory(.playback, mode: .default, options: [.duckOthers])
            try session.setActive(true)
            let p = try AVAudioPlayer(data: Self.ringtoneWAV())
            p.numberOfLoops = -1
            p.volume = 1.0
            p.prepareToPlay()
            p.play()
            player = p
        } catch {
            // 铃声起不来还有通知声音和震动兜底
            AudioServicesPlaySystemSound(1007)
        }
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        vibrateTimer?.invalidate()
        vibrateTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { _ in
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
    }

    func stop() {
        vibrateTimer?.invalidate()
        vibrateTimer = nil
        player?.stop()
        player = nil
    }

    /// 3 秒一循环：双音（440+480Hz）响 0.4 秒、停 0.2 秒、再响 0.4 秒、停 2 秒。
    private static func ringtoneWAV() -> Data {
        let sampleRate = 22050
        let duration = 3.0
        let frames = Int(Double(sampleRate) * duration)
        var samples = [Int16](repeating: 0, count: frames)
        let bursts: [(Double, Double)] = [(0.0, 0.4), (0.6, 1.0)]
        for i in 0..<frames {
            let t = Double(i) / Double(sampleRate)
            guard let burst = bursts.first(where: { t >= $0.0 && t < $0.1 }) else { continue }
            // 响铃段两端 10ms 淡入淡出，避免爆音
            let edge = min(t - burst.0, burst.1 - t)
            let envelope = min(1.0, edge / 0.01)
            let value = (sin(2 * Double.pi * 440 * t) + sin(2 * Double.pi * 480 * t)) * 0.32 * envelope
            samples[i] = Int16(max(-1.0, min(1.0, value)) * 32767)
        }
        var data = Data()
        let byteCount = frames * 2
        func appendString(_ s: String) { data.append(Data(s.utf8)) }
        func appendUInt32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendUInt16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        appendString("RIFF")
        appendUInt32(UInt32(36 + byteCount))
        appendString("WAVE")
        appendString("fmt ")
        appendUInt32(16)
        appendUInt16(1)                       // PCM
        appendUInt16(1)                       // 单声道
        appendUInt32(UInt32(sampleRate))
        appendUInt32(UInt32(sampleRate * 2))  // byte rate
        appendUInt16(2)                       // block align
        appendUInt16(16)                      // bits per sample
        appendString("data")
        appendUInt32(UInt32(byteCount))
        for s in samples { appendUInt16(UInt16(bitPattern: s)) }
        return data
    }
}
