import SwiftUI
import UIKit

@MainActor
final class SocialStore: ObservableObject {
    @Published var conversations: [Conversation] = []
    @Published var members: [ConversationMember] = []
    @Published var profilesById: [String: Profile] = [:]
    @Published var lastMessage: [String: ChatMessage] = [:]
    @Published var friendships: [Friendship] = []
    @Published var errorMessage: String?
    @Published var ignoredRequestIds: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "social.ignoredRequests") ?? [])

    var me: String { SocialSession.shared.userId ?? "" }

    var friends: [Profile] {
        friendships.filter { $0.status == "accepted" }.compactMap { f in
            profilesById[f.requester == me ? f.addressee : f.requester]
        }
    }

    var pendingRequests: [Friendship] {
        friendships.filter { $0.status == "pending" && $0.addressee == me && !ignoredRequestIds.contains($0.id) }
    }

    func title(for conv: Conversation) -> String {
        if conv.type == "group" { return conv.title.isEmpty ? "群聊" : conv.title }
        let other = members.first { $0.conversation_id == conv.id && $0.user_id != me }
        if let other, let p = profilesById[other.user_id] { return p.displayName }
        return "聊天"
    }

    func otherProfile(for conv: Conversation) -> Profile? {
        let other = members.first { $0.conversation_id == conv.id && $0.user_id != me }
        guard let other else { return nil }
        return profilesById[other.user_id]
    }

    func refresh() async {
        guard SocialSession.shared.isLoggedIn else { return }
        do {
            let (convs, mems) = try await SocialAPI.myConversations()
            conversations = convs
            members = mems
            friendships = try await SocialAPI.friendships()
            var ids = Set(mems.map { $0.user_id })
            for f in friendships { ids.insert(f.requester); ids.insert(f.addressee) }
            let profiles = try await SocialAPI.profiles(ids: Array(ids))
            for p in profiles { profilesById[p.id] = p }
            let recent = try await SocialAPI.recentMessages(conversationIds: convs.map { $0.id })
            var last: [String: ChatMessage] = [:]
            for m in recent where last[m.conversation_id] == nil { last[m.conversation_id] = m }
            lastMessage = last
            conversations = convs.sorted {
                let a = last[$0.id]?.created_at ?? $0.created_at ?? ""
                let b = last[$1.id]?.created_at ?? $1.created_at ?? ""
                return a > b
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func ignoreRequest(_ id: String) {
        ignoredRequestIds.insert(id)
        UserDefaults.standard.set(Array(ignoredRequestIds), forKey: "social.ignoredRequests")
    }
}

struct SocialRootView: View {
    @ObservedObject private var session = SocialSession.shared
    @StateObject private var store = SocialStore()
    @ObservedObject private var call = CallManager.shared

    var body: some View {
        ZStack {
            AppBackgroundView()
            Group {
                if session.isLoggedIn {
                    SocialHomeView(store: store)
                } else {
                    SocialLoginView()
                }
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { call.state != .idle },
            set: { if !$0, call.state != .idle { call.endCall(sendSignal: true) } }
        )) {
            CallView()
        }
        .task {
            while !Task.isCancelled {
                if session.isLoggedIn { await call.pollIncoming() }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }
}

struct SocialLoginView: View {
    @State private var phone = ""
    @State private var password = ""
    @State private var nickname = ""
    @State private var isRegister = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section(isRegister ? "注册账号" : "登录") {
                    TextField("手机号", text: $phone)
                        .keyboardType(.phonePad)
                    SecureField("密码（至少6位）", text: $password)
                    if isRegister {
                        TextField("昵称", text: $nickname)
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
                Section {
                    Button(busy ? "请稍等…" : (isRegister ? "注册并登录" : "登录")) {
                        Task { await submit() }
                    }
                    .disabled(busy || phone.count < 11 || password.count < 6)
                    Button(isRegister ? "已有账号，去登录" : "没有账号，去注册") {
                        isRegister.toggle(); error = nil
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background { AppBackgroundView() }
            .navigationTitle("账号登录")
            .toolbarBackground(.hidden, for: .navigationBar)
        }
    }

    private func submit() async {
        busy = true; error = nil
        do {
            if isRegister {
                try await SocialAPI.signUp(phone: phone, password: password,
                                           nickname: nickname.isEmpty ? phone : nickname)
            } else {
                try await SocialAPI.signIn(phone: phone, password: password)
            }
        } catch {
            self.error = error.localizedDescription
        }
        busy = false
    }
}

struct SocialHomeView: View {
    @ObservedObject var store: SocialStore
    @ObservedObject private var session = SocialSession.shared
    @State private var tab = 0
    @State private var showSearch = false
    @State private var showGroup = false
    @State private var path: [Conversation] = []
    @State private var openingFriendId: String?
    @State private var openError: String?

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    Text("聊天").tag(0)
                    Text(store.pendingRequests.isEmpty ? "好友" : "好友（\(store.pendingRequests.count)）").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                if tab == 0 { conversationList } else { friendList }
            }
            .background { AppBackgroundView() }
            .navigationTitle("社交")
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationDestination(for: Conversation.self) { conv in
                ChatView(conversation: conv, title: store.title(for: conv),
                         peerName: store.otherProfile(for: conv)?.displayName ?? store.title(for: conv))
            }
            .alert("打不开聊天", isPresented: Binding(
                get: { openError != nil },
                set: { if !$0 { openError = nil } }
            )) {
                Button("知道了", role: .cancel) { openError = nil }
            } message: {
                Text(openError ?? "")
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Menu {
                        Text("\(session.nickname) \(session.phone)")
                        Button("退出登录", role: .destructive) { session.logout() }
                    } label: { Image(systemName: "person.circle") }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button { showSearch = true } label: { Label("添加好友", systemImage: "person.badge.plus") }
                        Button { showGroup = true } label: { Label("建群聊", systemImage: "person.3") }
                    } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $showSearch) { AddFriendView(store: store) }
            .sheet(isPresented: $showGroup) {
                CreateGroupView(store: store) { conv in
                    Task {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        path = [conv]
                    }
                }
            }
            .task {
                while !Task.isCancelled {
                    await store.refresh()
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }

    private var conversationList: some View {
        List {
            if let err = store.errorMessage {
                Text(err).foregroundStyle(.red).font(.footnote)
            }
            ForEach(store.conversations) { conv in
                Button { path = [conv] } label: {
                    HStack {
                        Image(systemName: conv.type == "group" ? "person.3.fill" : "person.fill")
                            .frame(width: 36, height: 36)
                            .background(Color.blue.opacity(0.2), in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.title(for: conv)).foregroundStyle(.primary)
                            Text(lastText(conv)).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Text(socialTimeText(store.lastMessage[conv.id]?.created_at))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if store.conversations.isEmpty {
                Text("还没有聊天。点右上角 + 添加好友，输对方手机号。")
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func lastText(_ conv: Conversation) -> String {
        guard let m = store.lastMessage[conv.id] else { return "暂无消息" }
        return m.kind == "voice" ? "[语音]" : (m.body ?? "")
    }

    private var friendList: some View {
        List {
            if !store.pendingRequests.isEmpty {
                Section("好友请求") {
                    ForEach(store.pendingRequests) { req in
                        HStack {
                            Text(store.profilesById[req.requester]?.displayName ?? "有人")
                            Text(store.profilesById[req.requester]?.phone ?? "")
                                .font(.footnote).foregroundStyle(.secondary)
                            Spacer()
                            Button("同意") {
                                Task {
                                    try? await SocialAPI.acceptFriendship(id: req.id)
                                    await store.refresh()
                                }
                            }.buttonStyle(.borderedProminent)
                            Button("忽略") { store.ignoreRequest(req.id) }
                                .buttonStyle(.bordered)
                        }
                    }
                }
            }
            Section("我的好友") {
                ForEach(store.friends) { friend in
                    Button {
                        guard openingFriendId == nil else { return }
                        openingFriendId = friend.id
                        Task {
                            do {
                                let conv = try await SocialAPI.directConversation(with: friend.id)
                                await store.refresh()
                                path = [conv]
                            } catch {
                                openError = error.localizedDescription
                            }
                            openingFriendId = nil
                        }
                    } label: {
                        HStack {
                            Image(systemName: "person.fill")
                                .frame(width: 36, height: 36)
                                .background(Color.green.opacity(0.2), in: Circle())
                            VStack(alignment: .leading) {
                                Text(friend.displayName).foregroundStyle(.primary)
                                Text(friend.phone).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if openingFriendId == friend.id { ProgressView() }
                        }
                        .contentShape(Rectangle())
                    }
                    .disabled(openingFriendId != nil)
                }
                if store.friends.isEmpty {
                    Text("还没有好友，点右上角 + 按手机号添加。").foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }
}

struct AddFriendView: View {
    @ObservedObject var store: SocialStore
    @Environment(\.dismiss) private var dismiss
    @State private var phone = ""
    @State private var found: Profile?
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section("按手机号找人") {
                    HStack {
                        TextField("对方手机号", text: $phone).keyboardType(.phonePad)
                        Button("搜索") { Task { await search() } }
                            .disabled(busy || phone.count < 11)
                    }
                }
                if let found {
                    Section {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(found.displayName)
                                Text(found.phone).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("加好友") { Task { await add(found) } }
                                .buttonStyle(.borderedProminent)
                                .disabled(busy)
                        }
                    }
                }
                if let message { Section { Text(message) } }
            }
            .scrollContentBackground(.hidden)
            .background { AppBackgroundView() }
            .navigationTitle("添加好友")
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) { Button("关闭") { dismiss() } }
            }
        }
    }

    private func search() async {
        busy = true; message = nil; found = nil
        do {
            found = try await SocialAPI.searchProfile(phone: phone)
            if found == nil { message = "没找到这个手机号，对方可能还没注册" }
            if found?.id == SocialSession.shared.userId { message = "这是你自己"; found = nil }
        } catch { message = error.localizedDescription }
        busy = false
    }

    private func add(_ profile: Profile) async {
        busy = true
        do {
            try await SocialAPI.sendFriendRequest(to: profile.id)
            message = "请求已发送，等对方同意"
            await store.refresh()
        } catch { message = error.localizedDescription }
        busy = false
    }
}

struct CreateGroupView: View {
    @ObservedObject var store: SocialStore
    var onCreated: (Conversation) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var selected: Set<String> = []
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("群名") { TextField("比如：家人群", text: $title) }
                Section("选好友") {
                    ForEach(store.friends) { friend in
                        Button {
                            if selected.contains(friend.id) { selected.remove(friend.id) }
                            else { selected.insert(friend.id) }
                        } label: {
                            HStack {
                                Text(friend.displayName).foregroundStyle(.primary)
                                Spacer()
                                if selected.contains(friend.id) {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.blue)
                                }
                            }
                        }
                    }
                    if store.friends.isEmpty { Text("先加好友才能建群").foregroundStyle(.secondary) }
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
                Section {
                    Button(busy ? "创建中…" : "创建群聊") { Task { await create() } }
                        .disabled(busy || selected.isEmpty || title.isEmpty)
                }
            }
            .scrollContentBackground(.hidden)
            .background { AppBackgroundView() }
            .navigationTitle("建群聊")
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) { Button("关闭") { dismiss() } }
            }
        }
    }

    private func create() async {
        busy = true
        do {
            let me = SocialSession.shared.userId ?? ""
            let conv = try await SocialAPI.createConversation(
                type: "group", title: title, memberIds: [me] + Array(selected))
            await store.refresh()
            dismiss()
            onCreated(conv)
        } catch { self.error = error.localizedDescription }
        busy = false
    }
}
