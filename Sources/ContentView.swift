import SwiftUI
import UIKit
import AVFoundation
import PhotosUI

@MainActor
struct ContentView: View {
    @StateObject private var model = ReminderModel()
    @StateObject private var announcer = SpeechAnnouncer()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @AppStorage("speech.autoSpeak") private var autoSpeak = true
    @State private var hasSpokenThisLaunch = false
    @State private var pickerItem: PhotosPickerItem? = nil
    @State private var backgroundImage: UIImage? = nil

    var body: some View {
        ZStack {
            backgroundView

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(WeatherDates.dateOnly(context.date))
                                .font(.system(size: 38, weight: .bold, design: .rounded))
                                .minimumScaleFactor(0.65)
                                .lineLimit(1)
                            Text(WeatherDates.weekday(context.date))
                                .font(.system(size: 27, weight: .medium))
                                .foregroundStyle(.white.opacity(0.7))
                            weatherCard(at: context.date)
                                .padding(.top, 18)
                        }
                    }
                    reminderCard
                    forecastCard
                    settingsCard
                    Text("天气由 Open-Meteo 提供 · 怀来固定位置\n日期和提醒均使用北京时间。提醒采用最近一次获取的预报，打开 App 可更新未来 7 天排期。")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.5))
                        .lineSpacing(5)
                }
                .padding(24)
                .frame(maxWidth: 600, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await model.refresh() }
        }
        .tint(.cyan)
        .task {
            backgroundImage = BackgroundStore.load()
            await model.activate()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                Task { await model.activate() }
            }
        }
        // 天气首次加载成功后自动播报一次，之后刷新不重复播
        .onChange(of: model.weather?.fetchedAt) { _ in
            guard autoSpeak, !hasSpokenThisLaunch, model.weather != nil else { return }
            hasSpokenThisLaunch = true
            speakWeather()
        }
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

    @ViewBuilder
    private var backgroundView: some View {
        if let backgroundImage = backgroundImage {
            Image(uiImage: backgroundImage)
                .resizable()
                .scaledToFill()
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .clipped()
                .ignoresSafeArea()
                .overlay(Color.black.opacity(0.45).ignoresSafeArea())
        } else {
            LinearGradient(
                colors: [Color(red: 0.06, green: 0.10, blue: 0.19), .black],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
        }
    }

    private func speakWeather() {
        guard let weather = model.weather else { return }
        let now = Date()
        var text = "黄黄每日天气提醒。今天是\(WeatherDates.dateOnly(now))，\(WeatherDates.weekday(now))。"
        text += "怀来现在\(WeatherCondition.description(weather.weatherCode))，气温\(WeatherText.spokenTemperature(weather.temperature))。"
        if let today = weather.days.first(where: {
            WeatherDates.calendar.isDate($0.date, inSameDayAs: now)
        }) {
            text += "今天最高\(WeatherText.spokenTemperature(today.maximum))，最低\(WeatherText.spokenTemperature(today.minimum))。"
        }
        announcer.speak(text)
    }

    private var header: some View {
        HStack {
            Text("黄黄每日天气提醒")
                .font(.headline)
                .foregroundStyle(.white.opacity(0.85))
            Spacer()
            Button {
                Task { await model.refresh() }
            } label: {
                if model.isLoading {
                    ProgressView().tint(.cyan)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.title3.weight(.semibold))
                }
            }
            .frame(width: 44, height: 44)
            .disabled(model.isLoading)
            .accessibilityLabel("刷新天气和提醒")
        }
    }

    private func weatherCard(at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("河北 · 怀来", systemImage: "mappin.and.ellipse")
                .font(.headline)
                .foregroundStyle(.cyan)

            if let weather = model.weather {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(WeatherText.temperature(weather.temperature))
                            .font(.system(size: 58, weight: .light, design: .rounded))
                            .minimumScaleFactor(0.6)
                            .lineLimit(1)
                        Text(WeatherCondition.description(weather.weatherCode))
                            .font(.title3.weight(.medium))
                    }
                    Spacer(minLength: 0)
                    Image(systemName: WeatherCondition.symbol(weather.weatherCode))
                        .font(.system(size: 50))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.cyan)
                        .accessibilityHidden(true)
                }
                Divider().overlay(.white.opacity(0.1))
                if let today = weather.days.first(where: {
                    WeatherDates.calendar.isDate($0.date, inSameDayAs: date)
                }) {
                    Text("今日最高 \(WeatherText.temperature(today.maximum))   /   最低 \(WeatherText.temperature(today.minimum))")
                        .font(.subheadline)
                } else {
                    Text("今日最高 / 最低温暂无数据，请刷新")
                        .font(.subheadline)
                }
                Label(
                    "风速 \(weather.windSpeed.formatted(.number.precision(.fractionLength(1)))) km/h",
                    systemImage: "wind"
                )
                .font(.subheadline)
                Text("更新于 \(WeatherDates.updatedAt(weather.fetchedAt))")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.5))
            } else {
                Text(model.isLoading ? "正在获取天气…" : "暂无天气数据")
                    .font(.title3)
                    .padding(.vertical, 24)
            }

            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
    }

    private var reminderCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            Toggle(isOn: $model.reminderEnabled) {
                Label("每日定时提醒", systemImage: "bell.badge")
                    .font(.headline)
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
                .foregroundStyle(.white.opacity(0.65))
                .fixedSize(horizontal: false, vertical: true)

            if model.notificationsDenied {
                Button("前往系统设置开启通知") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
                .font(.subheadline.weight(.medium))
            }
        }
        .padding(22)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
    }

    private var forecastCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("未来七天天气预报", systemImage: "calendar")
                .font(.headline)
                .foregroundStyle(.cyan)

            if let weather = model.weather {
                ForEach(Array(weather.days.prefix(7).enumerated()), id: \.offset) { _, day in
                    forecastRow(day)
                }
            } else {
                Text(model.isLoading ? "正在获取预报…" : "暂无预报数据")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
    }

    private func forecastRow(_ day: ForecastDay) -> some View {
        let isToday = WeatherDates.calendar.isDate(day.date, inSameDayAs: Date())
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(isToday ? "今天" : WeatherDates.shortWeekday(day.date))
                    .font(.subheadline.weight(.semibold))
                Text(WeatherDates.monthDay(day.date))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
            }
            .frame(width: 64, alignment: .leading)

            Image(systemName: WeatherCondition.symbol(day.weatherCode))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.cyan)
                .frame(width: 28)

            Text(WeatherCondition.description(day.weatherCode))
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text("\(WeatherText.temperature(day.minimum)) ~ \(WeatherText.temperature(day.maximum))")
                .font(.subheadline.weight(.medium))
        }
        .padding(.vertical, 4)
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("播报与背景", systemImage: "slider.horizontal.3")
                .font(.headline)
                .foregroundStyle(.cyan)

            Toggle(isOn: $autoSpeak) {
                Label("打开 App 自动语音播报", systemImage: "speaker.wave.2")
                    .font(.subheadline)
            }
            .tint(.cyan)

            Button {
                speakWeather()
            } label: {
                Label("播报今日天气", systemImage: "play.circle")
                    .font(.subheadline.weight(.medium))
            }
            .disabled(model.weather == nil)

            PhotosPicker(selection: $pickerItem, matching: .images) {
                Label("更换背景图片", systemImage: "photo.on.rectangle")
                    .font(.subheadline.weight(.medium))
            }

            if backgroundImage != nil {
                Button(role: .destructive) {
                    BackgroundStore.clear()
                    backgroundImage = nil
                } label: {
                    Label("恢复默认背景", systemImage: "arrow.uturn.backward")
                        .font(.subheadline.weight(.medium))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
    }
}

// MARK: - 语音播报

@MainActor
final class SpeechAnnouncer: ObservableObject {
    private let synthesizer = AVSpeechSynthesizer()

    func speak(_ text: String) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.48
        utterance.pitchMultiplier = 1.0
        synthesizer.speak(utterance)
    }
}

// MARK: - 背景图片存储（App 沙盒 Documents）

enum BackgroundStore {
    private static var fileURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("background.jpg")
    }

    static func load() -> UIImage? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else {
            return nil
        }
        return UIImage(data: data)
    }

    static func save(_ image: UIImage) {
        guard let url = fileURL, let data = image.jpegData(compressionQuality: 0.85) else {
            return
        }
        try? data.write(to: url, options: [.atomic])
    }

    static func clear() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
