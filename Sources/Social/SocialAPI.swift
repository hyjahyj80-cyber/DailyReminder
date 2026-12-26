import Foundation

enum SupabaseConfig {
    static let baseURL = "https://czinxkaqnpdppgbeprib.supabase.co"
    static let publishableKey = "sb_publishable_21UnkVHORUJbzWCWOutUyA_ITRof6uu"
}

struct Profile: Codable, Identifiable, Hashable {
    var id: String
    var phone: String
    var nickname: String
    var created_at: String?
    var displayName: String { nickname.isEmpty ? phone : nickname }
}

struct Friendship: Codable, Identifiable {
    var id: String
    var requester: String
    var addressee: String
    var status: String
    var created_at: String?
}

struct Conversation: Codable, Identifiable, Hashable {
    var id: String
    var type: String
    var title: String
    var created_by: String
    var created_at: String?
}

struct ConversationMember: Codable {
    var conversation_id: String
    var user_id: String
    var joined_at: String?
}

struct ChatMessage: Codable, Identifiable {
    var id: String
    var conversation_id: String
    var sender: String
    var kind: String
    var body: String?
    var audio_url: String?
    var duration: Double?
    var created_at: String?
}

struct CallSignal: Codable, Identifiable {
    var id: String
    var conversation_id: String
    var sender: String
    var kind: String
    var payload: String
    var created_at: String?
}

/// 生活页条目：待办 / 买菜 / 快递取件码。
/// owner_id 为 nil 表示未登录时存在本机的条目（UserDefaults）。
struct LifeItem: Codable, Identifiable, Hashable {
    var id: String
    var owner_id: String?
    var kind: String
    var title: String
    var detail: String?
    var done: Bool
    var created_at: String?
}

struct AuthResponse: Codable {
    var access_token: String?
    var refresh_token: String?
    var user: AuthUser?
}
struct AuthUser: Codable { var id: String; var email: String? }

enum SocialError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

@MainActor
final class SocialSession: ObservableObject {
    static let shared = SocialSession()
    @Published var token: String?
    var refreshToken: String?
    @Published var userId: String?
    @Published var phone: String = ""
    @Published var nickname: String = ""
    var isLoggedIn: Bool { token != nil && userId != nil }
    private let defaults = UserDefaults.standard

    init() {
        token = defaults.string(forKey: "social.token")
        refreshToken = defaults.string(forKey: "social.refreshToken")
        userId = defaults.string(forKey: "social.userId")
        phone = defaults.string(forKey: "social.phone") ?? ""
        nickname = defaults.string(forKey: "social.nickname") ?? ""
    }

    func save(token: String, userId: String, phone: String, nickname: String, refreshToken: String? = nil) {
        self.token = token; self.userId = userId; self.phone = phone; self.nickname = nickname
        if let refreshToken {
            self.refreshToken = refreshToken
            defaults.set(refreshToken, forKey: "social.refreshToken")
        }
        defaults.set(token, forKey: "social.token")
        defaults.set(userId, forKey: "social.userId")
        defaults.set(phone, forKey: "social.phone")
        defaults.set(nickname, forKey: "social.nickname")
    }

    func updateUserId(_ id: String) {
        userId = id
        defaults.set(id, forKey: "social.userId")
    }

    func logout() {
        token = nil; refreshToken = nil; userId = nil
        defaults.removeObject(forKey: "social.token")
        defaults.removeObject(forKey: "social.refreshToken")
        defaults.removeObject(forKey: "social.userId")
    }
}

/// 串行化 token 刷新：多个请求同时撞上过期时只刷新一次，其余等同一个结果。
private actor TokenRefresher {
    static let shared = TokenRefresher()
    private var inFlight: Task<Bool, Never>?

    func refresh() async -> Bool {
        if let inFlight { return await inFlight.value }
        let task = Task { await SocialAPI.performTokenRefresh() }
        inFlight = task
        let result = await task.value
        inFlight = nil
        return result
    }
}

enum SocialAPI {
    static func email(for phone: String) -> String { "\(phone)@huanghuang.app" }

    /// 用 refresh_token 换新的 access_token（Supabase 刷新时会轮换 refresh_token，一并保存）。
    /// 直接走 URLSession，不经过 request()，避免递归重试。
    fileprivate static func performTokenRefresh() async -> Bool {
        guard let refreshToken = await SocialSession.shared.refreshToken,
              let url = URL(string: SupabaseConfig.baseURL + "/auth/v1/token?grant_type=refresh_token")
        else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(SupabaseConfig.publishableKey, forHTTPHeaderField: "apikey")
        req.setValue("Bearer \(SupabaseConfig.publishableKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = jsonBody(["refresh_token": refreshToken])
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let auth = try? JSONDecoder().decode(AuthResponse.self, from: data),
              let newToken = auth.access_token
        else { return false }
        let session = SocialSession.shared
        let oldUserId = await session.userId
        let oldPhone = await session.phone
        let oldNickname = await session.nickname
        await session.save(token: newToken,
                           userId: auth.user?.id ?? oldUserId ?? "",
                           phone: oldPhone,
                           nickname: oldNickname,
                           refreshToken: auth.refresh_token)
        return true
    }

    private static func request(path: String, method: String = "GET", body: Data? = nil,
                                contentType: String = "application/json",
                                authorized: Bool = true,
                                allowRefreshRetry: Bool = true,
                                preferReturnRepresentation: Bool = true) async throws -> Data {
        guard let url = URL(string: SupabaseConfig.baseURL + path) else {
            throw SocialError.message("地址错误")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(SupabaseConfig.publishableKey, forHTTPHeaderField: "apikey")
        if authorized, let token = await SocialSession.shared.token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        } else {
            req.setValue("Bearer \(SupabaseConfig.publishableKey)", forHTTPHeaderField: "Authorization")
        }
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        // conversation_members 批量插入时若 return=representation，返回好友那行要过
        // select 策略，而成员关系在同一语句里还没生效，会被 RLS 拦成 403。
        // 这类调用传 preferReturnRepresentation: false，走 return=minimal 不回行。
        req.setValue(preferReturnRepresentation ? "return=representation" : "return=minimal",
                     forHTTPHeaderField: "Prefer")
        req.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code >= 400 {
            // access_token 约 1 小时过期，过期后请求变匿名：401，或 RLS 拦截的 403。
            // 先用 refresh_token 刷新一次并重试原请求；只重试一次，不无限循环。
            if authorized, allowRefreshRetry, code == 401 || code == 403 {
                if await TokenRefresher.shared.refresh() {
                    return try await request(path: path, method: method, body: body,
                                             contentType: contentType, authorized: authorized,
                                             allowRefreshRetry: false,
                                             preferReturnRepresentation: preferReturnRepresentation)
                }
                throw SocialError.message("登录过期，请重新登录")
            }
            let text = String(data: data, encoding: .utf8) ?? ""
            throw SocialError.message(friendlyError(text, code: code))
        }
        return data
    }

    private static func friendlyError(_ text: String, code: Int) -> String {
        if text.contains("already registered") || text.contains("already been registered") { return "这个手机号已经注册了，直接登录" }
        if text.contains("Invalid login credentials") { return "手机号或密码不对" }
        if text.contains("Password should be") { return "密码至少 6 位" }
        if text.contains("duplicate key") { return "已经存在，不要重复添加" }
        if text.contains("life_items") || text.contains("PGRST205") {
            return "生活页后台还没建好，请先在 Supabase 后台运行「生活页.sql」再刷新"
        }
        if code == 401 { return "登录过期，请重新登录" }
        return "出错了（\(code)）：\(String(text.prefix(120)))"
    }

    private static func jsonBody(_ dict: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
    }

    // MARK: Auth
    static func signUp(phone: String, password: String, nickname: String) async throws {
        let body = jsonBody(["email": email(for: phone), "password": password])
        let data = try await request(path: "/auth/v1/signup", method: "POST", body: body, authorized: false)
        let auth = try JSONDecoder().decode(AuthResponse.self, from: data)
        guard let token = auth.access_token, let uid = auth.user?.id else {
            throw SocialError.message("注册成功但没拿到登录状态，请直接登录")
        }
        await SocialSession.shared.save(token: token, userId: uid, phone: phone, nickname: nickname,
                                        refreshToken: auth.refresh_token)
        _ = try await request(path: "/rest/v1/profiles", method: "POST",
                              body: jsonBody(["id": uid, "phone": phone, "nickname": nickname]))
    }

    static func signIn(phone: String, password: String) async throws {
        let body = jsonBody(["email": email(for: phone), "password": password])
        let data = try await request(path: "/auth/v1/token?grant_type=password", method: "POST", body: body, authorized: false)
        let auth = try JSONDecoder().decode(AuthResponse.self, from: data)
        guard let token = auth.access_token, let uid = auth.user?.id else {
            throw SocialError.message("登录失败")
        }
        await SocialSession.shared.save(token: token, userId: uid, phone: phone, nickname: "",
                                        refreshToken: auth.refresh_token)
        if let me = try? await profile(id: uid) {
            await SocialSession.shared.save(token: token, userId: uid, phone: me.phone, nickname: me.nickname)
        } else {
            _ = try? await request(path: "/rest/v1/profiles", method: "POST",
                                   body: jsonBody(["id": uid, "phone": phone, "nickname": ""]))
        }
    }

    /// 向服务端确认当前 token 对应的 uid，并校准本地存的 userId。
    /// 本地 userId 可能与 token 里的 uid 不一致（如旧版本残留），RLS 会按
    /// auth.uid() 校验 created_by/requester，不一致就 403。校准失败抛错提示重新登录。
    static func fetchCurrentUserId() async throws -> String {
        let data: Data
        do {
            data = try await request(path: "/auth/v1/user")
        } catch {
            throw SocialError.message("登录状态失效，请重新登录")
        }
        guard let user = try? JSONDecoder().decode(AuthUser.self, from: data), !user.id.isEmpty else {
            throw SocialError.message("登录状态失效，请重新登录")
        }
        await SocialSession.shared.updateUserId(user.id)
        return user.id
    }

    // MARK: Profiles / friends
    static func profile(id: String) async throws -> Profile? {
        let data = try await request(path: "/rest/v1/profiles?id=eq.\(id)&select=*")
        return try JSONDecoder().decode([Profile].self, from: data).first
    }

    /// 按手机号精确找好友：走 RPC（security definer），profiles 表本身不再全公开，
    /// 登录用户没法再拉全量手机号列表。隐私 SQL 还没跑时 RPC 不存在（404），
    /// 回退旧的直查，保证新版 App 在跑 SQL 前后都能用。
    static func searchProfile(phone: String) async throws -> Profile? {
        do {
            let data = try await request(path: "/rest/v1/rpc/search_profile_by_phone", method: "POST",
                                         body: jsonBody(["p_phone": phone]))
            return try JSONDecoder().decode([Profile].self, from: data).first
        } catch {
            let data = try await request(path: "/rest/v1/profiles?phone=eq.\(phone)&select=*")
            return try JSONDecoder().decode([Profile].self, from: data).first
        }
    }

    /// 按 id 批量查昵称（好友列表/群成员/通知发件人）：走 RPC，只返回自己、
    /// 好友（含待同意）和同会话成员的资料。隐私 SQL 没跑时回退旧直查。
    static func profiles(ids: [String]) async throws -> [Profile] {
        guard !ids.isEmpty else { return [] }
        do {
            let body = (try? JSONSerialization.data(withJSONObject: ["p_ids": ids])) ?? Data()
            let data = try await request(path: "/rest/v1/rpc/profiles_by_ids", method: "POST", body: body)
            return try JSONDecoder().decode([Profile].self, from: data)
        } catch {
            let list = ids.joined(separator: ",")
            let data = try await request(path: "/rest/v1/profiles?id=in.(\(list))&select=*")
            return try JSONDecoder().decode([Profile].self, from: data)
        }
    }

    static func friendships() async throws -> [Friendship] {
        guard let me = await SocialSession.shared.userId else { return [] }
        let data = try await request(path: "/rest/v1/friendships?or=(requester.eq.\(me),addressee.eq.\(me))&select=*&order=created_at.desc")
        return try JSONDecoder().decode([Friendship].self, from: data)
    }

    static func sendFriendRequest(to otherId: String) async throws {
        let me = try await fetchCurrentUserId()
        _ = try await request(path: "/rest/v1/friendships", method: "POST",
                              body: jsonBody(["requester": me, "addressee": otherId, "status": "pending"]))
    }

    static func acceptFriendship(id: String) async throws {
        _ = try await request(path: "/rest/v1/friendships?id=eq.\(id)", method: "PATCH",
                              body: jsonBody(["status": "accepted"]))
    }

    // MARK: Conversations
    static func myConversations() async throws -> (conversations: [Conversation], members: [ConversationMember]) {
        guard let me = await SocialSession.shared.userId else { return ([], []) }
        let mData = try await request(path: "/rest/v1/conversation_members?user_id=eq.\(me)&select=*")
        let myMembers = try JSONDecoder().decode([ConversationMember].self, from: mData)
        let ids = myMembers.map { $0.conversation_id }
        guard !ids.isEmpty else { return ([], []) }
        let list = ids.joined(separator: ",")
        let cData = try await request(path: "/rest/v1/conversations?id=in.(\(list))&select=*&order=created_at.desc")
        let convs = try JSONDecoder().decode([Conversation].self, from: cData)
        let allData = try await request(path: "/rest/v1/conversation_members?conversation_id=in.(\(list))&select=*")
        let members = try JSONDecoder().decode([ConversationMember].self, from: allData)
        return (convs, members)
    }

    static func createConversation(type: String, title: String, memberIds: [String]) async throws -> Conversation {
        let staleMe = await SocialSession.shared.userId
        let me = try await fetchCurrentUserId()
        let data = try await request(path: "/rest/v1/conversations", method: "POST",
                                     body: jsonBody(["type": type, "title": title, "created_by": me]))
        guard let conv = try JSONDecoder().decode([Conversation].self, from: data).first else {
            throw SocialError.message("建会话失败")
        }
        // 成员名单里若带了校准前的旧 id，换成校准后的；并确保自己在名单里。
        var members = memberIds.map { $0 == staleMe ? me : $0 }
        if !members.contains(me) { members.append(me) }
        let rows: [[String: Any]] = members.map { ["conversation_id": conv.id, "user_id": $0] }
        let rowsData = (try? JSONSerialization.data(withJSONObject: rows)) ?? Data()
        _ = try await request(path: "/rest/v1/conversation_members", method: "POST", body: rowsData,
                              preferReturnRepresentation: false)
        return conv
    }

    static func directConversation(with otherId: String) async throws -> Conversation {
        let me = try await fetchCurrentUserId()
        let (convs, members) = try await myConversations()
        for conv in convs where conv.type == "direct" {
            let ids = Set(members.filter { $0.conversation_id == conv.id }.map { $0.user_id })
            if ids == Set([me, otherId]) { return conv }
        }
        return try await createConversation(type: "direct", title: "", memberIds: [me, otherId])
    }

    // MARK: Messages
    static func messages(conversationId: String) async throws -> [ChatMessage] {
        let data = try await request(path: "/rest/v1/messages?conversation_id=eq.\(conversationId)&select=*&order=created_at.asc&limit=500")
        return try JSONDecoder().decode([ChatMessage].self, from: data)
    }

    static func recentMessages(conversationIds: [String]) async throws -> [ChatMessage] {
        guard !conversationIds.isEmpty else { return [] }
        let list = conversationIds.joined(separator: ",")
        let data = try await request(path: "/rest/v1/messages?conversation_id=in.(\(list))&select=*&order=created_at.desc&limit=200")
        return try JSONDecoder().decode([ChatMessage].self, from: data)
    }

    /// 别人发的最新一条消息（消息提醒建水位用）。
    /// RLS 已限制只能读自己参与的会话，不用再带会话 id 列表。
    static func latestIncomingMessage() async throws -> ChatMessage? {
        guard let me = await SocialSession.shared.userId else { return nil }
        let data = try await request(path: "/rest/v1/messages?sender=neq.\(me)&select=*&order=created_at.desc&limit=1")
        return try JSONDecoder().decode([ChatMessage].self, from: data).first
    }

    /// 水位之后别人发的新消息（消息提醒轮询用，since 为 UTC ...Z 格式）。
    static func newIncomingMessages(since: String) async throws -> [ChatMessage] {
        guard let me = await SocialSession.shared.userId else { return [] }
        let data = try await request(path: "/rest/v1/messages?sender=neq.\(me)&created_at=gt.\(since)&select=*&order=created_at.asc&limit=50")
        return try JSONDecoder().decode([ChatMessage].self, from: data)
    }

    static func sendText(conversationId: String, body: String) async throws {
        guard let me = await SocialSession.shared.userId else { return }
        _ = try await request(path: "/rest/v1/messages", method: "POST",
                              body: jsonBody(["conversation_id": conversationId, "sender": me, "kind": "text", "body": body]))
    }

    static func sendVoice(conversationId: String, fileURL: URL, duration: Double) async throws {
        guard let me = await SocialSession.shared.userId else { return }
        let name = "\(UUID().uuidString).m4a"
        let audio = try Data(contentsOf: fileURL)
        _ = try await request(path: "/storage/v1/object/voice/\(name)", method: "POST",
                              body: audio, contentType: "audio/mp4")
        // audio_url 只存 storage 路径（文件名），不存公开 URL：
        // bucket 改私密后，播放时再用登录 token 签 1 小时临时链接。
        _ = try await request(path: "/rest/v1/messages", method: "POST",
                              body: jsonBody(["conversation_id": conversationId, "sender": me, "kind": "voice",
                                              "audio_url": name, "duration": duration]))
    }

    /// 语音播放地址：新消息 audio_url 是 storage 路径，签临时链接再播；
    /// 旧消息存的是完整公开 URL，提取出文件名同样走签名（bucket 改私密后
    /// 旧语音也能播）；签名失败（比如隐私 SQL 还没跑、策略没生效）时
    /// 回退公开 URL，尽量不断。
    static func voicePlaybackURL(audioRef: String) async throws -> URL {
        let path = voiceStoragePath(from: audioRef)
        guard let path, !path.isEmpty else {
            guard let url = URL(string: audioRef) else { throw SocialError.message("语音地址不对") }
            return url
        }
        do {
            let data = try await request(path: "/storage/v1/object/sign/voice/\(path)", method: "POST",
                                         body: jsonBody(["expiresIn": 3600]))
            struct SignResponse: Decodable { var signedURL: String }
            let signed = try JSONDecoder().decode(SignResponse.self, from: data).signedURL
            if signed.hasPrefix("http"), let url = URL(string: signed) { return url }
            let full = signed.hasPrefix("/storage/v1")
                ? SupabaseConfig.baseURL + signed
                : SupabaseConfig.baseURL + "/storage/v1" + (signed.hasPrefix("/") ? signed : "/" + signed)
            guard let url = URL(string: full) else { throw SocialError.message("语音地址不对") }
            return url
        } catch {
            // 签名拿不到时回退公开链接（bucket 还是 public 时能播）
            if audioRef.hasPrefix("http"), let url = URL(string: audioRef) { return url }
            guard let url = URL(string: "\(SupabaseConfig.baseURL)/storage/v1/object/public/voice/\(path)") else {
                throw SocialError.message("语音打不开，请重新登录再试")
            }
            return url
        }
    }

    /// 从 audio_url 里提取 voice bucket 内的路径：
    /// 新格式就是文件名；旧格式是 .../object/public/voice/<文件名>。
    private static func voiceStoragePath(from audioRef: String) -> String? {
        if let range = audioRef.range(of: "/object/public/voice/") {
            let rest = String(audioRef[range.upperBound...])
            return rest.split(separator: "?").first.map(String.init)
        }
        if audioRef.hasPrefix("http") { return nil }
        if audioRef.hasPrefix("voice/") { return String(audioRef.dropFirst("voice/".count)) }
        return audioRef
    }

    // MARK: Call signals
    static func sendSignal(conversationId: String, kind: String, payload: String) async throws {
        guard let me = await SocialSession.shared.userId else { return }
        _ = try await request(path: "/rest/v1/call_signals", method: "POST",
                              body: jsonBody(["conversation_id": conversationId, "sender": me, "kind": kind, "payload": payload]))
    }

    static func signals(conversationId: String, after: String?) async throws -> [CallSignal] {
        guard let me = await SocialSession.shared.userId else { return [] }
        var path = "/rest/v1/call_signals?conversation_id=eq.\(conversationId)&sender=neq.\(me)&select=*&order=created_at.asc&limit=500"
        if let after {
            // created_at 带 +00:00 时区，不编码的话 + 在 query 里会被解成空格，
            // 第二轮轮询起就查不到 answer/ICE，通话永远卡在接通中。
            // 用 gte 不用 gt：与上一条同时间戳的信令不会被跳过，
            // 重复拉到的靠 processedSignalIds 去重。
            let encoded = after.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? after
            path += "&created_at=gte.\(encoded)"
        }
        let data = try await request(path: path)
        return try JSONDecoder().decode([CallSignal].self, from: data)
    }

    static func recentRings() async throws -> [CallSignal] {
        guard let me = await SocialSession.shared.userId else { return [] }
        let data = try await request(path: "/rest/v1/call_signals?kind=eq.ring&sender=neq.\(me)&select=*&order=created_at.desc&limit=5")
        return try JSONDecoder().decode([CallSignal].self, from: data)
    }

    // MARK: 生活页（待办 / 买菜 / 快递取件码，好友共享）
    // RLS 已限制只能读自己和好友（accepted）的条目，不用再带 owner 列表。
    static func lifeItems() async throws -> [LifeItem] {
        let data = try await request(
            path: "/rest/v1/life_items?select=*&order=created_at.desc&limit=500")
        return try JSONDecoder().decode([LifeItem].self, from: data)
    }

    static func addLifeItem(kind: String, title: String, detail: String) async throws -> LifeItem {
        let me = try await fetchCurrentUserId()
        let data = try await request(path: "/rest/v1/life_items", method: "POST",
                                     body: jsonBody(["owner_id": me, "kind": kind,
                                                     "title": title, "detail": detail,
                                                     "done": false]))
        guard let item = try JSONDecoder().decode([LifeItem].self, from: data).first else {
            throw SocialError.message("添加失败，请重试")
        }
        return item
    }

    static func setLifeItemDone(id: String, done: Bool) async throws {
        _ = try await request(path: "/rest/v1/life_items?id=eq.\(id)", method: "PATCH",
                              body: jsonBody(["done": done]))
    }

    static func deleteLifeItem(id: String) async throws {
        _ = try await request(path: "/rest/v1/life_items?id=eq.\(id)", method: "DELETE")
    }
}

func socialTimeText(_ iso: String?) -> String {
    guard let iso else { return "" }
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var date = parser.date(from: iso)
    if date == nil {
        parser.formatOptions = [.withInternetDateTime]
        date = parser.date(from: iso)
    }
    guard let date else { return "" }
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "zh_CN")
    fmt.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M月d日 HH:mm"
    return fmt.string(from: date)
}

func parseISODate(_ iso: String?) -> Date? {
    guard let iso else { return nil }
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = parser.date(from: iso) { return d }
    parser.formatOptions = [.withInternetDateTime]
    return parser.date(from: iso)
}
