import SwiftUI
import UIKit

// MARK: - 生活页（底部 tab：天气 / 日期 / 生活 / 美食 / 设置）
// 待办事项、买菜清单、快递取件码三类列表，可添加 / 勾选完成 / 删除。
// 登录后走 Supabase life_items 表，自己加的条目好友账号也能看见（RLS 把关）；
// 未登录时存在本机（UserDefaults），登录后可一键同步到账户。

enum LifeKind: String, CaseIterable, Identifiable {
    case todo, grocery, pickup

    var id: String { rawValue }

    var title: String {
        switch self {
        case .todo: return "待办"
        case .grocery: return "买菜"
        case .pickup: return "快递"
        }
    }

    var icon: String {
        switch self {
        case .todo: return "checklist"
        case .grocery: return "basket.fill"
        case .pickup: return "shippingbox.fill"
        }
    }

    var color: Color {
        switch self {
        case .todo: return .cyan
        case .grocery: return .green
        case .pickup: return .orange
        }
    }

    var titlePlaceholder: String {
        switch self {
        case .todo: return "要做的事，比如：交电费"
        case .grocery: return "买什么，比如：西红柿"
        case .pickup: return "快递，比如：菜鸟驿站 · 顺丰"
        }
    }

    var detailPlaceholder: String {
        switch self {
        case .todo: return "备注（可不填）"
        case .grocery: return "数量 / 备注，比如：2斤"
        case .pickup: return "取件码，比如：3-2-1088"
        }
    }

    var emptyText: String {
        switch self {
        case .todo: return "还没有待办，在上面添加一件吧。"
        case .grocery: return "买菜清单是空的，想起什么先记下来。"
        case .pickup: return "没有待取的快递，收到取件短信把取件码记这里。"
        }
    }
}

@MainActor
final class LifeStore: ObservableObject {
    @Published var items: [LifeItem] = []
    @Published var localItems: [LifeItem] = []
    @Published var profilesById: [String: Profile] = [:]
    @Published var errorMessage: String?
    @Published var isLoading = false

    private let localKey = "life.localItems"

    init() {
        loadLocal()
        if !SocialSession.shared.isLoggedIn {
            items = localItems
        }
    }

    var me: String { SocialSession.shared.userId ?? "" }

    func items(for kind: LifeKind) -> [LifeItem] {
        items.filter { $0.kind == kind.rawValue }
            .sorted { a, b in
                if a.done != b.done { return !a.done }
                return (a.created_at ?? "") > (b.created_at ?? "")
            }
    }

    func ownerName(for item: LifeItem) -> String? {
        guard let owner = item.owner_id, owner != me else { return nil }
        return profilesById[owner]?.displayName ?? "好友"
    }

    // MARK: 本机存储（未登录）

    private func loadLocal() {
        guard let data = UserDefaults.standard.data(forKey: localKey),
              let decoded = try? JSONDecoder().decode([LifeItem].self, from: data)
        else { return }
        localItems = decoded
    }

    private func saveLocal() {
        if let data = try? JSONEncoder().encode(localItems) {
            UserDefaults.standard.set(data, forKey: localKey)
        }
    }

    // MARK: 刷新

    func refresh() async {
        loadLocal()
        guard SocialSession.shared.isLoggedIn else {
            items = localItems
            errorMessage = nil
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            items = try await SocialAPI.lifeItems()
            errorMessage = nil
            let ownerIds = Array(Set(items.compactMap { $0.owner_id }))
            if !ownerIds.isEmpty,
               let profiles = try? await SocialAPI.profiles(ids: ownerIds) {
                for p in profiles { profilesById[p.id] = p }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: 增删改

    func add(kind: LifeKind, title: String, detail: String) async {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        if SocialSession.shared.isLoggedIn {
            do {
                let item = try await SocialAPI.addLifeItem(
                    kind: kind.rawValue, title: cleanTitle, detail: cleanDetail)
                items.insert(item, at: 0)
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            let item = LifeItem(id: UUID().uuidString, owner_id: nil,
                                kind: kind.rawValue, title: cleanTitle,
                                detail: cleanDetail, done: false,
                                created_at: ISO8601DateFormatter().string(from: Date()))
            localItems.insert(item, at: 0)
            saveLocal()
            items = localItems
        }
    }

    func toggle(_ item: LifeItem) async {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        let newDone = !items[index].done
        items[index].done = newDone
        if SocialSession.shared.isLoggedIn {
            do {
                try await SocialAPI.setLifeItemDone(id: item.id, done: newDone)
                errorMessage = nil
            } catch {
                if let i = items.firstIndex(where: { $0.id == item.id }) {
                    items[i].done = !newDone
                }
                errorMessage = error.localizedDescription
            }
        } else {
            if let i = localItems.firstIndex(where: { $0.id == item.id }) {
                localItems[i].done = newDone
                saveLocal()
            }
        }
    }

    func delete(_ item: LifeItem) async {
        let removed = items.first { $0.id == item.id }
        items.removeAll { $0.id == item.id }
        if SocialSession.shared.isLoggedIn {
            do {
                try await SocialAPI.deleteLifeItem(id: item.id)
                errorMessage = nil
            } catch {
                if let removed { items.append(removed) }
                errorMessage = error.localizedDescription
            }
        } else {
            localItems.removeAll { $0.id == item.id }
            saveLocal()
        }
    }

    /// 登录后把本机条目同步到账户（同步成功的从本机清掉，不重复）
    func syncLocalToAccount() async {
        guard SocialSession.shared.isLoggedIn, !localItems.isEmpty else { return }
        for item in localItems {
            do {
                _ = try await SocialAPI.addLifeItem(
                    kind: item.kind, title: item.title, detail: item.detail ?? "")
                localItems.removeAll { $0.id == item.id }
                saveLocal()
            } catch {
                errorMessage = error.localizedDescription
                break
            }
        }
        await refresh()
    }
}

struct LifeView: View {
    @ObservedObject private var session = SocialSession.shared
    @StateObject private var store = LifeStore()
    @StateObject private var socialStore = SocialStore()
    @State private var kind: LifeKind = .todo
    @State private var newTitle = ""
    @State private var newDetail = ""
    @State private var showLogin = false
    @State private var showAddFriend = false
    @State private var copiedId: String?

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackgroundView()
                VStack(spacing: 12) {
                    header
                    Picker("", selection: $kind) {
                        ForEach(LifeKind.allCases) { k in
                            Label(k.title, systemImage: k.icon).tag(k)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)

                    addCard
                    accountCard
                    itemList
                }
                .padding(.top, 8)
            }
            .navigationBarHidden(true)
        }
        .tint(.cyan)
        .sheet(isPresented: $showLogin) { SocialLoginView() }
        .sheet(isPresented: $showAddFriend, onDismiss: {
            Task { await socialStore.refresh() }
        }) {
            AddFriendView(store: socialStore)
        }
        .onChange(of: session.isLoggedIn) { loggedIn in
            if loggedIn { showLogin = false }
            Task {
                await store.refresh()
                if loggedIn { await socialStore.refresh() }
            }
        }
        .task {
            await store.refresh()
            if session.isLoggedIn { await socialStore.refresh() }
            // 登录状态下定时刷新，对方刚加的条目不用手动刷就能看见
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if session.isLoggedIn { await store.refresh() }
            }
        }
    }

    private var header: some View {
        HStack {
            Text("生活")
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            Spacer()
            if store.isLoading { ProgressView().tint(.white) }
            Button {
                Task { await store.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 20)
    }

    private var addCard: some View {
        VStack(spacing: 10) {
            TextField(kind.titlePlaceholder, text: $newTitle)
                .submitLabel(.next)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(.white)
            HStack(spacing: 10) {
                TextField(kind.detailPlaceholder, text: $newDetail)
                    .submitLabel(.done)
                    .autocorrectionDisabled(kind == .pickup)
                    .textInputAutocapitalization(kind == .pickup ? .characters : .sentences)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    .foregroundStyle(.white)
                    .onSubmit { submitAdd() }
                Button {
                    submitAdd()
                } label: {
                    Label("添加", systemImage: "plus")
                        .font(.headline)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(kind.color.opacity(
                            newTitle.trimmingCharacters(in: .whitespaces).isEmpty ? 0.3 : 0.9),
                            in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white)
                }
                .disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(14)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 16)
    }

    private func submitAdd() {
        let title = newTitle
        let detail = newDetail
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        newTitle = ""
        newDetail = ""
        Task { await store.add(kind: kind, title: title, detail: detail) }
    }

    /// 账号/共享状态卡：未登录提示登录共享；登录后显示好友共享与添加好友
    private var accountCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.isLoggedIn {
                HStack(spacing: 8) {
                    Image(systemName: "person.2.fill").foregroundStyle(.cyan)
                    Text(socialStore.friends.isEmpty
                         ? "已登录 \(session.nickname.isEmpty ? session.phone : session.nickname)，加好友后清单就能共享"
                         : "清单与 \(socialStore.friends.count) 位好友共享，对方加的这里也能看见")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.85))
                    Spacer(minLength: 0)
                    Button("添加好友") { showAddFriend = true }
                        .font(.footnote.weight(.semibold))
                }
                ForEach(socialStore.pendingRequests) { req in
                    HStack(spacing: 8) {
                        Text("\(socialStore.profilesById[req.requester]?.displayName ?? "有人") 想加你好友")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.85))
                        Spacer(minLength: 0)
                        Button("同意") {
                            Task {
                                try? await SocialAPI.acceptFriendship(id: req.id)
                                await socialStore.refresh()
                                await store.refresh()
                            }
                        }
                        .font(.footnote.weight(.semibold))
                        Button("忽略") { socialStore.ignoreRequest(req.id) }
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
                if !store.localItems.isEmpty {
                    Button {
                        Task { await store.syncLocalToAccount() }
                    } label: {
                        Label("把本机 \(store.localItems.count) 条同步到账户共享",
                              systemImage: "icloud.and.arrow.up")
                            .font(.footnote.weight(.semibold))
                    }
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .foregroundStyle(.orange)
                    Text("未登录：清单只存在本机。登录后可和好友共享，买菜、取件码对方也能看见。")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.85))
                    Spacer(minLength: 0)
                    Button("登录") { showLogin = true }
                        .font(.footnote.weight(.semibold))
                }
            }
            if let error = store.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 16)
    }

    private var itemList: some View {
        let list = store.items(for: kind)
        let pending = list.filter { !$0.done }
        let finished = list.filter { $0.done }
        return List {
            if list.isEmpty {
                Text(kind.emptyText)
                    .foregroundStyle(.white.opacity(0.65))
                    .listRowBackground(Color.white.opacity(0.06))
            }
            if !pending.isEmpty {
                Section {
                    ForEach(pending) { item in itemRow(item) }
                        .onDelete { offsets in deleteItems(pending, at: offsets) }
                } header: {
                    Text("未完成（\(pending.count)）")
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            if !finished.isEmpty {
                Section {
                    ForEach(finished) { item in itemRow(item) }
                        .onDelete { offsets in deleteItems(finished, at: offsets) }
                } header: {
                    Text("已完成（\(finished.count)）")
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func deleteItems(_ list: [LifeItem], at offsets: IndexSet) {
        for index in offsets {
            let item = list[index]
            Task { await store.delete(item) }
        }
    }

    private func itemRow(_ item: LifeItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                Task { await store.toggle(item) }
            } label: {
                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(item.done ? .green : .white.opacity(0.6))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(item.done ? .white.opacity(0.45) : .white)
                    .strikethrough(item.done)
                if let detail = item.detail, !detail.isEmpty {
                    if kind == .pickup {
                        HStack(spacing: 8) {
                            Text(detail)
                                .font(.system(size: 22, weight: .bold, design: .monospaced))
                                .foregroundStyle(item.done ? .white.opacity(0.4) : .orange)
                                .textSelection(.enabled)
                            Button {
                                UIPasteboard.general.string = detail
                                copiedId = item.id
                            } label: {
                                Label(copiedId == item.id ? "已复制" : "复制",
                                      systemImage: copiedId == item.id
                                          ? "checkmark.circle.fill" : "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.cyan)
                        }
                    } else {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }
                HStack(spacing: 6) {
                    if let owner = store.ownerName(for: item) {
                        Text("\(owner) 添加")
                    }
                    Text(socialTimeText(item.created_at))
                }
                .font(.caption)
                .foregroundStyle(.white.opacity(0.45))
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .listRowBackground(Color.white.opacity(0.06))
    }
}
