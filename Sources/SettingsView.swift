import SwiftUI
import UIKit
import AVFoundation
import PhotosUI

// MARK: - 检查更新（查 GitHub 最新 release）

@MainActor
final class UpdateChecker: ObservableObject {
    /// 当前安装包对应的 GitHub 编译号（build-xxx），每次出新包时同步改这里
    static let currentBuild = 257

    @Published private(set) var latestBuild: Int? = nil
    @Published private(set) var downloadURL: URL? = nil
    @Published private(set) var isChecking = false
    @Published private(set) var hasChecked = false
    @Published private(set) var checkFailed = false

    var hasUpdate: Bool {
        guard let latestBuild = latestBuild else { return false }
        return latestBuild > Self.currentBuild
    }

    private struct Release: Decodable {
        struct Asset: Decodable {
            let browser_download_url: String
        }
        let tag_name: String
        let assets: [Asset]
    }

    func check() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        guard let url = URL(string:
            "https://api.github.com/repos/hyjahyj80-cyber/DailyReminder/releases/latest")
        else { return }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("DailyReminder-iOS", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                checkFailed = true
                hasChecked = true
                return
            }
            let release = try JSONDecoder().decode(Release.self, from: data)
            // tag_name 形如 "build-256"
            let digits = release.tag_name.filter { $0.isNumber }
            latestBuild = Int(digits)
            if let first = release.assets.first {
                downloadURL = URL(string: first.browser_download_url)
            }
            checkFailed = latestBuild == nil
            hasChecked = true
        } catch {
            checkFailed = true
            hasChecked = true
        }
    }
}

// MARK: - 设置页

@MainActor
struct SettingsView: View {
    @ObservedObject var model: ReminderModel
    @ObservedObject var updateChecker: UpdateChecker
    @Binding var backgroundImage: UIImage?

    @StateObject private var announcer = SpeechAnnouncer()
    @StateObject private var recorder = VoiceRecorder()
    @Environment(\.openURL) private var openURL
    @AppStorage("speech.autoSpeak") private var autoSpeak = true
    @AppStorage("speech.name") private var speechName = "每日天气提醒"
    @AppStorage("speech.voiceIdentifier") private var voiceIdentifier = ""
    @AppStorage("speech.rate") private var speechRate = 0.48
    @AppStorage("recording.useForNotification") private var useRecordingForNotification = false
    @AppStorage("recording.playFirst") private var playRecordingFirst = false
    @AppStorage(HolidayNotifier.enabledKey) private var holidayEnabled = true
    @AppStorage(HolidayNotifier.advanceDaysKey) private var holidayAdvanceDays = 0
    @State private var pickerItem: PhotosPickerItem? = nil
    @State private var copiedWechat = false
    @ObservedObject private var session = SocialSession.shared
    @State private var accountPhone = ""
    @State private var accountPassword = ""
    @State private var accountNickname = ""
    @State private var accountIsRegister = false
    @State private var accountBusy = false
    @State private var accountError: String?

    var body: some View {
        NavigationStack {
            Form {
                accountSection
                reminderSection
                holidaySection
                speechSection
                updateSection
            }
            .navigationTitle("设置")
        }
        .tint(.cyan)
        .onChange(of: pickerItem) { item in
            guard let item = item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    BackgroundStore.save(image)
                    backgroundImage = image
                }
                pickerItem = nil
            }
        }
    }

    // MARK: 账户

    private var accountSection: some View {
        Section {
            if session.isLoggedIn {
                HStack(spacing: 12) {
                    Image(systemName: "person.circle.fill")
                        .font(.title)
                        .foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.nickname.isEmpty ? session.phone : session.nickname)
                            .font(.headline)
                        if !session.nickname.isEmpty {
                            Text(session.phone)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Button(role: .destructive) {
                    session.logout()
                } label: {
                    Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                }
            } else {
                TextField("手机号", text: $accountPhone)
                    .keyboardType(.phonePad)
                SecureField("密码（至少6位）", text: $accountPassword)
                if accountIsRegister {
                    TextField("昵称", text: $accountNickname)
                }
                if let accountError {
                    Text(accountError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                Button {
                    Task { await submitAccount() }
                } label: {
                    HStack {
                        Label(accountBusy ? "请稍等…" : (accountIsRegister ? "注册并登录" : "登录"),
                              systemImage: "person.crop.circle")
                        if accountBusy {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(accountBusy || accountPhone.count < 11 || accountPassword.count < 6)
                Button(accountIsRegister ? "已有账号，去登录" : "没有账号，去注册") {
                    accountIsRegister.toggle()
                    accountError = nil
                }
            }
        } header: {
            Text("账户")
        } footer: {
            Text(session.isLoggedIn
                 ? "生活页的待办、买菜清单和快递取件码会与好友共享，对方加的你也能看见。"
                 : "登录后生活页的待办、买菜清单和快递取件码可与好友共享；未登录时只存在本机。")
        }
    }

    private func submitAccount() async {
        accountBusy = true
        accountError = nil
        do {
            if accountIsRegister {
                try await SocialAPI.signUp(
                    phone: accountPhone, password: accountPassword,
                    nickname: accountNickname.isEmpty ? accountPhone : accountNickname)
            } else {
                try await SocialAPI.signIn(phone: accountPhone, password: accountPassword)
            }
            accountPassword = ""
        } catch {
            accountError = error.localizedDescription
        }
        accountBusy = false
    }

    // MARK: 每日定时提醒

    private var reminderSection: some View {
        Section {
            Toggle(isOn: $model.reminderEnabled) {
                Label("每日定时提醒", systemImage: "bell.badge")
            }
            .tint(.cyan)

            DatePicker(
                "提醒时间",
                selection: Binding(
                    get: { model.reminderTime },
                    set: { model.setReminderTime($0) }
                ),
                displayedComponents: .hourAndMinute
            )
            .disabled(!model.reminderEnabled)

            Text(model.notificationMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)

            if model.notificationsDenied {
                Button("前往系统设置开启通知") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
            }
        } header: {
            Text("每日定时提醒")
        } footer: {
            Text("到点发通知提醒，点开通知自动语音播报天气。提醒采用最近一次获取的预报，打开 App 可更新未来 7 天排期。")
        }
    }

    // MARK: 重要日期提醒

    private var holidaySection: some View {
        Section {
            Toggle(isOn: $holidayEnabled) {
                Label("重要日期提醒", systemImage: "gift.fill")
            }
            .tint(.cyan)
            .onChange(of: holidayEnabled) { _ in
                Task { await HolidayNotifier.refresh() }
            }

            Picker(selection: $holidayAdvanceDays) {
                Text("节日当天早上 8 点").tag(0)
                Text("提前 1 天").tag(1)
                Text("提前 3 天").tag(3)
            } label: {
                Label("提醒时间", systemImage: "calendar.badge.clock")
            }
            .disabled(!holidayEnabled)
            .onChange(of: holidayAdvanceDays) { _ in
                Task { await HolidayNotifier.refresh() }
            }

            NavigationLink {
                HolidayListView()
            } label: {
                Label("未来一年节日", systemImage: "list.bullet")
            }
        } header: {
            Text("重要日期提醒")
        } footer: {
            Text("春节、圣诞节、妇女节、母亲节等重要日期，到点发通知提醒。打开 App 时会自动排好未来一年的节日。")
        }
    }

    // MARK: 播报与背景

    private var speechSection: some View {
        Section {
            Toggle(isOn: $model.useLiveLocation) {
                Label("使用实时位置天气", systemImage: "location.fill")
            }
            .tint(.cyan)

            Toggle(isOn: $autoSpeak) {
                Label("打开 App 自动语音播报", systemImage: "speaker.wave.2")
            }
            .tint(.cyan)

            VStack(alignment: .leading, spacing: 10) {
                Label("播报名字", systemImage: "textformat")
                TextField("留空不念名字", text: $speechName)
                    .submitLabel(.done)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.primary.opacity(0.06))
                    .cornerRadius(10)
            }
            .padding(.vertical, 4)

            voiceSettings
            recordingSettings

            PhotosPicker(selection: $pickerItem, matching: .images) {
                Label("更换背景图片", systemImage: "photo.on.rectangle")
            }

            if backgroundImage != nil {
                Button(role: .destructive) {
                    BackgroundStore.clear()
                    backgroundImage = nil
                } label: {
                    Label("恢复默认背景", systemImage: "arrow.uturn.backward")
                }
            }
        } header: {
            Text("播报与背景")
        }
    }

    private var chineseVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("zh") }
            .sorted { $0.name < $1.name }
    }

    private var voiceSettings: some View {
        Group {
            Picker(selection: $voiceIdentifier) {
                Text("系统默认中文").tag("")
                ForEach(chineseVoices, id: \.identifier) { voice in
                    Text("\(voice.name)（\(voice.language)）").tag(voice.identifier)
                }
            } label: {
                Label("播报声音", systemImage: "person.wave.2")
            }
            .pickerStyle(.menu)

            HStack {
                Text("语速")
                Slider(value: $speechRate, in: 0.35...0.65)
                Text(String(format: "%.2f", speechRate))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Button {
                let name = speechName.trimmingCharacters(in: .whitespacesAndNewlines)
                announcer.speak(name.isEmpty ? "你好，今天天气不错。" : "你好，我是\(name)，今天天气不错。",
                                voiceIdentifier: voiceIdentifier, rate: Float(speechRate))
            } label: {
                Label("试听声音", systemImage: "play.circle")
            }

            Text("想要更多声音：在 iPhone 设置 → 辅助功能 → 朗读内容 → 声音 里下载中文声音（如晓晓等增强版），下载后会自动出现在上面的列表里。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var recordingSettings: some View {
        Group {
            Label("我的录音", systemImage: "mic.circle")
            Text("录一段自己的声音（最长 30 秒），可以当每日提醒的通知铃声。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 16) {
                Button {
                    if recorder.isRecording {
                        recorder.stopRecording()
                        model.reschedule()
                    } else {
                        recorder.startRecording()
                    }
                } label: {
                    Label(recorder.isRecording ? "停止（\(recorder.secondsLeft)秒）" : "开始录音",
                          systemImage: recorder.isRecording ? "stop.circle.fill" : "record.circle")
                        .foregroundStyle(recorder.isRecording ? .red : .cyan)
                }
                if recorder.hasRecording && !recorder.isRecording {
                    Button {
                        recorder.play()
                    } label: {
                        Label("试听", systemImage: "play.circle")
                    }
                    Button(role: .destructive) {
                        recorder.deleteRecording()
                        model.reschedule()
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
            if let message = recorder.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Toggle(isOn: $useRecordingForNotification) {
                Text("提醒用我的录音当铃声")
            }
            .tint(.cyan)
            .disabled(!recorder.hasRecording)
            .onChange(of: useRecordingForNotification) { _ in model.reschedule() }
            Toggle(isOn: $playRecordingFirst) {
                Text("播报前先放我的录音")
            }
            .tint(.cyan)
            .disabled(!recorder.hasRecording)
        }
    }

    // MARK: 检查更新

    private var updateSection: some View {
        Section {
            HStack {
                Label("当前版本", systemImage: "app.badge")
                Spacer()
                Text("2.1（build-\(UpdateChecker.currentBuild)）")
                    .foregroundStyle(.secondary)
            }

            if updateChecker.hasUpdate, let latest = updateChecker.latestBuild {
                Label("有新版本 build-\(latest)", systemImage: "arrow.down.circle.fill")
                    .foregroundStyle(.orange)
                    .font(.headline)
                if let downloadURL = updateChecker.downloadURL {
                    Button {
                        openURL(downloadURL)
                    } label: {
                        Label("下载更新", systemImage: "square.and.arrow.down")
                            .font(.headline)
                    }
                }
                Text("下载安装包后，用 SideKite 覆盖安装即可，设置和聊天记录都保留。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if updateChecker.checkFailed {
                Text("检查更新失败，请检查网络后重试。")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            } else if updateChecker.hasChecked {
                Label("已是最新版本", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }

            Button {
                Task { await updateChecker.check() }
            } label: {
                HStack {
                    Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                    if updateChecker.isChecking {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(updateChecker.isChecking)

            HStack {
                Label("作者微信", systemImage: "message.fill")
                Spacer()
                Text("HYJ-9-25")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Button {
                UIPasteboard.general.string = "HYJ-9-25"
                copiedWechat = true
            } label: {
                Label(copiedWechat ? "已复制，去微信添加" : "复制作者微信号",
                      systemImage: copiedWechat ? "checkmark.circle.fill" : "doc.on.doc")
            }
        } header: {
            Text("软件更新")
        }
    }
}

// MARK: - 未来一年节日列表

struct HolidayListView: View {
    var body: some View {
        List(HolidayCalendar.upcoming(withinDays: 365)) { holiday in
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(holiday.name)
                        .font(.body.weight(.semibold))
                    Text("\(WeatherDates.dateOnly(holiday.date)) \(WeatherDates.shortWeekday(holiday.date))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text(holiday.countdownText())
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(holiday.daysFromToday() == 0 ? .orange : .cyan)
            }
            .padding(.vertical, 2)
        }
        .navigationTitle("未来一年节日")
        .navigationBarTitleDisplayMode(.inline)
    }
}
