import SwiftUI
import UIKit
import UserNotifications

@main
struct DailyReminderApp: App {
    private let notificationDelegate = NotificationDelegate()
    @StateObject private var model = ReminderModel()
    @StateObject private var updateChecker = UpdateChecker()
    @State private var backgroundImage: UIImage? = BackgroundStore.load()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        UNUserNotificationCenter.current().delegate = notificationDelegate
        // 旧默认播报名字迁移：存的是旧名就换成新名，用户自己改过的其他名字不动
        if UserDefaults.standard.string(forKey: "speech.name") == "黄黄每日天气提醒" {
            UserDefaults.standard.set("每日天气提醒", forKey: "speech.name")
        }
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                ContentView(model: model, backgroundImage: $backgroundImage)
                    .tabItem { Label("天气", systemImage: "cloud.sun.fill") }
                HolidayView()
                    .tabItem { Label("日期", systemImage: "gift.fill") }
                SocialRootView()
                    .tabItem { Label("社交", systemImage: "message.fill") }
                FoodView()
                    .tabItem { Label("美食", systemImage: "fork.knife") }
                SettingsView(model: model, updateChecker: updateChecker,
                             backgroundImage: $backgroundImage)
                    .tabItem { Label("设置", systemImage: "gearshape.fill") }
                    .badge(updateChecker.hasUpdate ? 1 : 0)
            }
                .preferredColorScheme(.dark)
                .environment(\.locale, Locale(identifier: "zh_CN"))
                .environment(\.calendar, WeatherDates.calendar)
                .environment(\.timeZone, WeatherDates.timeZone)
                .task {
                    // 消息提醒轮询（不在聊天页时横幅+提示音，来电铃声在 CallManager）
                    MessageNotifier.shared.start()
                    // 重要日期提醒：打开 App 时刷新未来一年节日排期
                    await HolidayNotifier.refresh()
                    // 启动时自动检查一次更新，有新版在「设置」tab 显示红点
                    await updateChecker.check()
                }
                .onChange(of: scenePhase) { phase in
                    switch phase {
                    case .active:
                        // 回前台：结束后台宽限并立刻轮询消息/来电，
                        // 再按当前位置刷新天气、重排未来 7 天提醒
                        MessageNotifier.shared.enteredForeground()
                        Task {
                            await model.refresh()
                            await HolidayNotifier.refresh()
                        }
                    case .background:
                        // 切后台：申请约 30 秒宽限继续轮询消息/来电弹通知
                        MessageNotifier.shared.enteredBackground()
                    default:
                        // .inactive（下拉通知栏/来电界面等）：只更新前台标记
                        MessageNotifier.shared.isAppActive = false
                    }
                }
        }
    }
}

final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // 社交消息/来电通知前台不带系统声音：提示音和铃声由
        // MessageNotifier / CallRinger 自己播，避免双响。
        // App 在后台时不走这里，通知自带的 .default 声音照常响。
        let id = notification.request.identifier
        if id.hasPrefix("social-msg-") || id.hasPrefix("social-call-") {
            completionHandler([.banner, .list])
        } else {
            completionHandler([.banner, .list, .sound])
        }
    }
}

@MainActor
final class ReminderModel: ObservableObject {
    @Published private(set) var weather: WeatherSnapshot? = nil
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String? = nil
    @Published private(set) var notificationMessage = "正在准备提醒…"
    @Published private(set) var notificationsDenied = false
    @Published private(set) var locationMessage: String? = nil
    @Published var useLiveLocation: Bool {
        didSet {
            guard oldValue != useLiveLocation else { return }
            defaults.set(useLiveLocation, forKey: "location.useLive")
            Task { await refresh() }
        }
    }
    @Published private(set) var hour: Int
    @Published private(set) var minute: Int
    @Published var reminderEnabled: Bool {
        didSet {
            guard oldValue != reminderEnabled else { return }
            defaults.set(reminderEnabled, forKey: "reminder.enabled")
            requestSchedule()
        }
    }

    private let defaults: UserDefaults
    private let center = UNUserNotificationCenter.current()
    private var scheduleRevision = 0
    private var schedulingTask: Task<Void, Never>?
    private let identifiers = (0..<7).map { "daily-reminder.\($0)" }
    private let locationProvider = LocationProvider()
    private var hasRefreshedThisLaunch = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            "reminder.enabled": true,
            "reminder.hour": 8,
            "reminder.minute": 0,
            "location.useLive": true
        ])
        reminderEnabled = defaults.bool(forKey: "reminder.enabled")
        useLiveLocation = defaults.bool(forKey: "location.useLive")
        hour = min(23, max(0, defaults.integer(forKey: "reminder.hour")))
        minute = min(59, max(0, defaults.integer(forKey: "reminder.minute")))
        if let data = defaults.data(forKey: "weather.cache") {
            weather = try? JSONDecoder().decode(WeatherSnapshot.self, from: data)
        }
    }

    var reminderTime: Date {
        WeatherDates.calendar.date(
            bySettingHour: hour, minute: minute, second: 0, of: Date()
        ) ?? Date()
    }

    func setReminderTime(_ date: Date) {
        let components = WeatherDates.calendar.dateComponents([.hour, .minute], from: date)
        let newHour = components.hour ?? 8
        let newMinute = components.minute ?? 0
        guard hour != newHour || minute != newMinute else { return }
        hour = newHour
        minute = newMinute
        defaults.set(hour, forKey: "reminder.hour")
        defaults.set(minute, forKey: "reminder.minute")
        requestSchedule()
    }

    func reschedule() {
        requestSchedule()
    }

    func activate() async {
        requestSchedule()
        // 打开 App 只定位刷新一次；之后靠手动刷新按钮重新定位
        guard !hasRefreshedThisLaunch else { return }
        hasRefreshedThisLaunch = true
        await refresh()
    }

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        var place = WeatherPlace.fallback
        if useLiveLocation {
            if let current = await locationProvider.currentPlace() {
                place = current
                locationMessage = nil
            } else if let cached = weather {
                // 定位失败先用上次地点，不直接跳回怀来
                place = WeatherPlace(name: cached.placeName,
                                     latitude: cached.latitude,
                                     longitude: cached.longitude,
                                     isCurrentLocation: false)
                locationMessage = "定位失败或未授权，当前显示上次位置（\(cached.placeName)）天气。可在系统设置里允许定位后点刷新。"
            } else {
                locationMessage = "定位失败或未授权，当前显示怀来天气。可在系统设置里允许定位后点刷新。"
            }
        } else {
            locationMessage = nil
        }
        do {
            let snapshot = try await WeatherService.fetch(place: place)
            weather = snapshot
            if let data = try? JSONEncoder().encode(snapshot) {
                defaults.set(data, forKey: "weather.cache")
            }
        } catch {
            errorMessage = weather == nil
                ? "天气获取失败，请检查网络后刷新。"
                : "刷新失败，当前显示缓存天气。"
        }
        requestSchedule()
    }

    // 串行处理排期；等待权限或系统接口期间的设置变更会触发下一轮。
    private func requestSchedule() {
        scheduleRevision += 1
        guard schedulingTask == nil else { return }
        schedulingTask = Task { [weak self] in
            guard let self = self else { return }
            while true {
                let revision = self.scheduleRevision
                await self.rebuildNotifications(
                    enabled: self.reminderEnabled,
                    hour: self.hour,
                    minute: self.minute,
                    snapshot: self.weather
                )
                if revision == self.scheduleRevision { break }
            }
            self.schedulingTask = nil
        }
    }

    // 把包内图标复制到临时目录再做附件（系统会接管附件文件，不能直接用包内路径）
    private static func iconAttachment(index: Int) -> UNNotificationAttachment? {
        guard let source = Bundle.main.url(
            forResource: "IconNotification", withExtension: "png"
        ) ?? Bundle.main.url(
            forResource: "IconNotification", withExtension: "png",
            subdirectory: "Resources"
        ) else { return nil }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("icon-notification-\(index).png")
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
            return try UNNotificationAttachment(
                identifier: "app-icon-\(index)", url: destination, options: nil)
        } catch {
            return nil
        }
    }

    private func rebuildNotifications(
        enabled: Bool, hour: Int, minute: Int, snapshot: WeatherSnapshot?
    ) async {
        notificationsDenied = false
        guard enabled else {
            center.removePendingNotificationRequests(withIdentifiers: identifiers)
            notificationMessage = "提醒已关闭。"
            return
        }

        var settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            do {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
                settings = await center.notificationSettings()
            } catch {
                notificationMessage = "无法请求通知权限，请稍后重试。"
                return
            }
        }

        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        default:
            center.removePendingNotificationRequests(withIdentifiers: identifiers)
            notificationsDenied = settings.authorizationStatus == .denied
            notificationMessage = "通知权限未开启，请在系统设置中允许通知。"
            return
        }

        guard let snapshot = snapshot else {
            notificationMessage = "等待天气数据，已保留现有提醒。"
            return
        }

        let now = Date()
        let upcoming: [(ForecastDay, Date)] = snapshot.days.compactMap { day in
            guard let date = WeatherDates.calendar.date(
                bySettingHour: hour, minute: minute, second: 0, of: day.date
            ), date > now else { return nil }
            return (day, date)
        }.sorted { $0.1 < $1.1 }
        let planned = Array(upcoming.prefix(7))
        guard !planned.isEmpty else {
            notificationMessage = "预报已过期，请联网刷新；已保留现有提醒。"
            return
        }

        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        var scheduledCount = 0
        for (index, item) in planned.enumerated() {
            let (day, date) = item
            let content = UNMutableNotificationContent()
            content.title = "\(WeatherDates.fullDate(day.date)) · 每日天气提醒"
            let precip = PrecipitationSummary.text(
                for: PrecipitationSummary.hours(in: snapshot, for: day))
            content.body = "\(snapshot.placeName)：\(WeatherCondition.description(day.weatherCode))，最高 \(WeatherText.temperature(day.maximum))，最低 \(WeatherText.temperature(day.minimum))。\(precip)。穿衣提醒：\(ClothingAdvice.text(for: day))点开听语音播报。"
            if defaults.bool(forKey: "recording.useForNotification"),
               RecordingStore.exists {
                content.sound = UNNotificationSound(
                    named: UNNotificationSoundName(RecordingStore.fileName))
            } else {
                content.sound = .default
            }
            // 通知附件图（App 图标）；附件失败不影响通知本身
            if let attachment = Self.iconAttachment(index: index) {
                content.attachments = [attachment]
            }
            var components = WeatherDates.calendar.dateComponents(
                [.year, .month, .day, .hour, .minute, .second], from: date
            )
            components.calendar = WeatherDates.calendar
            components.timeZone = WeatherDates.timeZone
            let request = UNNotificationRequest(
                identifier: identifiers[index],
                content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
            )
            do {
                try await center.add(request)
                scheduledCount += 1
            } catch {
                // 继续安排剩余日期，并在界面显示实际成功数量。
            }
        }
        let time = String(format: "%02d:%02d", hour, minute)
        if scheduledCount != planned.count {
            notificationMessage = "已安排 \(scheduledCount) 天提醒，部分排期失败，请刷新重试。"
        } else if scheduledCount < 7 {
            notificationMessage = "北京时间 \(time) 提醒；当前预报可安排 \(scheduledCount) 天，请联网刷新补足 7 天。"
        } else {
            notificationMessage = "已安排未来 7 次提醒，每天北京时间 \(time)。"
        }
    }
}
