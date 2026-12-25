import SwiftUI
import UIKit
import AVFoundation
import PhotosUI

@MainActor
struct ContentView: View {
    @StateObject private var model = ReminderModel()
    @StateObject private var announcer = SpeechAnnouncer()
    @StateObject private var recorder = VoiceRecorder()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @AppStorage("speech.autoSpeak") private var autoSpeak = true
    @AppStorage("speech.voiceIdentifier") private var voiceIdentifier = ""
    @AppStorage("speech.rate") private var speechRate = 0.48
    @AppStorage("recording.useForNotification") private var useRecordingForNotification = false
    @AppStorage("recording.playFirst") private var playRecordingFirst = false
    @State private var wasBackground = false
    @State private var hasSpokenThisLaunch = false
    @State private var pickerItem: PhotosPickerItem? = nil
    @State private var backgroundImage: UIImage? = nil

    var body: some View {
        NavigationStack {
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
                            clothingCard
                        }
                    }
                    reminderCard
                    forecastCard
                    settingsCard
                    Text("天气由 Open-Meteo 提供 · 默认跟随实时位置，定位失败显示怀来\n日期和提醒均使用北京时间。提醒采用最近一次获取的预报，打开 App 可更新未来 7 天排期。")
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
        .navigationBarHidden(true)
        }
        .tint(.cyan)
        .task {
            backgroundImage = BackgroundStore.load()
            await model.activate()
            // 断网只有缓存时 fetchedAt 不变，这里兜底播报一次（点通知打开也走这条）
            if autoSpeak, !hasSpokenThisLaunch, model.weather != nil {
                hasSpokenThisLaunch = true
                speakWeather()
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                wasBackground = true
            }
            if phase == .active {
                Task { await model.activate() }
                // 从后台点通知/图标回来时自动播报
                if wasBackground, autoSpeak, model.weather != nil {
                    wasBackground = false
                    speakWeather()
                }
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
        text += "\(weather.placeName)现在\(WeatherCondition.description(weather.weatherCode))，气温\(WeatherText.spokenTemperature(weather.temperature))。"
        if let today = weather.days.first(where: {
            WeatherDates.calendar.isDate($0.date, inSameDayAs: now)
        }) {
            text += "今天最高\(WeatherText.spokenTemperature(today.maximum))，最低\(WeatherText.spokenTemperature(today.minimum))。"
            text += PrecipitationSummary.text(
                for: PrecipitationSummary.hours(in: weather, for: today)) + "。"
            text += "穿衣提醒：" + ClothingAdvice.text(for: today)
        }
        if playRecordingFirst, RecordingStore.exists {
            announcer.playRecordingThenSpeak(
                url: RecordingStore.fileURL, text: text,
                voiceIdentifier: voiceIdentifier, rate: Float(speechRate))
        } else {
            announcer.speak(text, voiceIdentifier: voiceIdentifier, rate: Float(speechRate))
        }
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
            Label(model.weather?.placeName ?? (model.useLiveLocation ? "正在定位…" : "怀来"),
                  systemImage: model.useLiveLocation ? "location.fill" : "mappin.and.ellipse")
                .font(.headline)
                .foregroundStyle(.cyan)
            if let locationMessage = model.locationMessage {
                Text(locationMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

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
            Label("未来七天天气预报\(model.weather.map { " · \($0.placeName)" } ?? "")", systemImage: "calendar")
                .font(.headline)
                .foregroundStyle(.cyan)

            if let weather = model.weather {
                ForEach(Array(weather.days.prefix(7).enumerated()), id: \.offset) { _, day in
                    NavigationLink {
                        DayDetailView(day: day, placeName: weather.placeName, hours: PrecipitationSummary.hours(in: weather, for: day))
                    } label: {
                        forecastRow(day)
                    }
                    .buttonStyle(.plain)
                }
                Text("点任意一天查看逐小时天气和下雨下雪时段")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.5))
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
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.4))
        }
        .padding(.vertical, 4)
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("播报与背景", systemImage: "slider.horizontal.3")
                .font(.headline)
                .foregroundStyle(.cyan)

            Toggle(isOn: $model.useLiveLocation) {
                Label("使用实时位置天气", systemImage: "location.fill")
                    .font(.subheadline)
            }
            .tint(.cyan)
            Text("开着时显示你所在县/市的天气（如在涿鹿县就显示涿鹿县）；关掉或定位失败则显示怀来。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)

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

            Divider().overlay(.white.opacity(0.1))
            voiceSettings
            Divider().overlay(.white.opacity(0.1))
            recordingSettings
            Divider().overlay(.white.opacity(0.1))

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

    private var clothingCard: some View {
        Group {
            if let weather = model.weather,
               let today = weather.days.first(where: {
                   WeatherDates.calendar.isDate($0.date, inSameDayAs: Date())
               }) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("穿衣提醒", systemImage: "tshirt")
                        .font(.headline)
                        .foregroundStyle(.cyan)
                    Text(ClothingAdvice.text(for: today))
                        .font(.subheadline)
                    Text(PrecipitationSummary.text(
                        for: PrecipitationSummary.hours(in: weather, for: today)))
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
            }
        }
    }

    private var chineseVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("zh") }
            .sorted { $0.name < $1.name }
    }

    private var voiceSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("播报声音", systemImage: "person.wave.2")
                .font(.subheadline.weight(.semibold))
            Picker("声音", selection: $voiceIdentifier) {
                Text("系统默认中文").tag("")
                ForEach(chineseVoices, id: \.identifier) { voice in
                    Text("\(voice.name)（\(voice.language)）").tag(voice.identifier)
                }
            }
            .pickerStyle(.menu)
            HStack {
                Text("语速").font(.subheadline)
                Slider(value: $speechRate, in: 0.35...0.65)
                Text(String(format: "%.2f", speechRate))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
            }
            Button {
                announcer.speak("你好，我是黄黄每日天气提醒，今天天气不错。",
                                voiceIdentifier: voiceIdentifier, rate: Float(speechRate))
            } label: {
                Label("试听声音", systemImage: "play.circle")
                    .font(.subheadline.weight(.medium))
            }
            Text("想要更多声音：在 iPhone 设置 → 辅助功能 → 朗读内容 → 声音 里下载中文声音（如晓晓等增强版），下载后会自动出现在上面的列表里。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var recordingSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("我的录音", systemImage: "mic.circle")
                .font(.subheadline.weight(.semibold))
            Text("录一段自己的声音（最长 30 秒），可以当每日提醒的通知铃声，比如录一句「黄英杰起床看天气了」。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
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
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(recorder.isRecording ? .red : .cyan)
                }
                if recorder.hasRecording && !recorder.isRecording {
                    Button {
                        recorder.play()
                    } label: {
                        Label("试听", systemImage: "play.circle")
                            .font(.subheadline.weight(.medium))
                    }
                    Button(role: .destructive) {
                        recorder.deleteRecording()
                        model.reschedule()
                    } label: {
                        Label("删除", systemImage: "trash")
                            .font(.subheadline.weight(.medium))
                    }
                }
            }
            if let message = recorder.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Toggle(isOn: $useRecordingForNotification) {
                Text("提醒用我的录音当铃声").font(.subheadline)
            }
            .tint(.cyan)
            .disabled(!recorder.hasRecording)
            .onChange(of: useRecordingForNotification) { _ in model.reschedule() }
            Toggle(isOn: $playRecordingFirst) {
                Text("播报前先放我的录音").font(.subheadline)
            }
            .tint(.cyan)
            .disabled(!recorder.hasRecording)
        }
    }
}

// MARK: - 语音播报

@MainActor
final class SpeechAnnouncer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var pendingText: String?
    private var pendingVoiceIdentifier = ""
    private var pendingRate: Float = 0.48

    func speak(_ text: String, voiceIdentifier: String = "", rate: Float = 0.48) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        if !voiceIdentifier.isEmpty,
           let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        }
        utterance.rate = rate
        utterance.pitchMultiplier = 1.0
        synthesizer.speak(utterance)
    }

    func playRecordingThenSpeak(url: URL, text: String,
                                voiceIdentifier: String, rate: Float) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        guard let audioPlayer = try? AVAudioPlayer(contentsOf: url) else {
            speak(text, voiceIdentifier: voiceIdentifier, rate: rate)
            return
        }
        pendingText = text
        pendingVoiceIdentifier = voiceIdentifier
        pendingRate = rate
        player = audioPlayer
        audioPlayer.delegate = self
        audioPlayer.play()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            if let text = self.pendingText {
                self.pendingText = nil
                self.speak(text, voiceIdentifier: self.pendingVoiceIdentifier,
                           rate: self.pendingRate)
            }
        }
    }
}

// MARK: - 我的录音（存 Library/Sounds，可作通知铃声）

enum RecordingStore {
    static let fileName = "myvoice.wav"
    static var fileURL: URL {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let sounds = library.appendingPathComponent("Sounds", isDirectory: true)
        try? FileManager.default.createDirectory(at: sounds, withIntermediateDirectories: true)
        return sounds.appendingPathComponent(fileName)
    }
    static var exists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }
}

@MainActor
final class VoiceRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    @Published private(set) var isRecording = false
    @Published private(set) var hasRecording = RecordingStore.exists
    @Published private(set) var secondsLeft = 30
    @Published private(set) var message: String? = nil
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var timer: Timer?

    func startRecording() {
        let session = AVAudioSession.sharedInstance()
        session.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self = self else { return }
                guard granted else {
                    self.message = "没有麦克风权限，请在系统设置里允许本 App 使用麦克风。"
                    return
                }
                self.beginRecording()
            }
        }
    }

    private func beginRecording() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker])
            try session.setActive(true)
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: 22050.0,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
            let audioRecorder = try AVAudioRecorder(url: RecordingStore.fileURL,
                                                    settings: settings)
            audioRecorder.delegate = self
            audioRecorder.record(forDuration: 29)
            recorder = audioRecorder
            isRecording = true
            secondsLeft = 30
            message = nil
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self = self, self.isRecording else { return }
                    self.secondsLeft = max(0, self.secondsLeft - 1)
                }
            }
        } catch {
            message = "录音启动失败，请重试。"
        }
    }

    func stopRecording() {
        recorder?.stop()
    }

    func play() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
        player = try? AVAudioPlayer(contentsOf: RecordingStore.fileURL)
        player?.play()
    }

    func deleteRecording() {
        try? FileManager.default.removeItem(at: RecordingStore.fileURL)
        hasRecording = false
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder,
                                                     successfully flag: Bool) {
        Task { @MainActor in
            self.isRecording = false
            self.timer?.invalidate()
            self.hasRecording = RecordingStore.exists
            if !flag {
                self.message = "录音没有保存成功，请重新录。"
            }
        }
    }
}

// MARK: - 某天逐小时详情

struct DayDetailView: View {
    let day: ForecastDay
    var placeName: String = WeatherPlace.fallback.name
    let hours: [HourlyPoint]

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.06, green: 0.10, blue: 0.19), .black],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(WeatherDates.fullDate(day.date))
                            .font(.title3.weight(.bold))
                        Text("\(placeName) · \(WeatherCondition.description(day.weatherCode)) · \(WeatherText.temperature(day.minimum)) ~ \(WeatherText.temperature(day.maximum))")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.75))
                        Label(PrecipitationSummary.text(for: hours),
                              systemImage: hours.contains(where: { $0.isSnow })
                                ? "cloud.snow.fill" : "cloud.rain.fill")
                            .font(.headline)
                            .foregroundStyle(.cyan)
                        Text("穿衣提醒：" + ClothingAdvice.text(for: day))
                            .font(.subheadline)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))

                    if hours.isEmpty {
                        Text("暂无逐小时数据，请联网刷新后再看。")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.65))
                    } else {
                        VStack(spacing: 0) {
                            ForEach(hours) { point in
                                hourRow(point)
                                if point.hour != 23 {
                                    Divider().overlay(.white.opacity(0.08))
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
                    }
                }
                .padding(24)
            }
        }
        .navigationTitle(WeatherDates.monthDay(day.date))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func hourRow(_ point: HourlyPoint) -> some View {
        HStack(spacing: 10) {
            Text(String(format: "%02d时", point.hour))
                .font(.subheadline.monospacedDigit())
                .frame(width: 48, alignment: .leading)
            Image(systemName: WeatherCondition.symbol(point.weatherCode))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(point.hasPrecipitation ? .cyan : .white.opacity(0.7))
                .frame(width: 26)
            Text(WeatherCondition.description(point.weatherCode))
                .font(.subheadline)
                .frame(width: 64, alignment: .leading)
            Text(WeatherText.temperature(point.temperature))
                .font(.subheadline.weight(.medium))
                .frame(width: 52, alignment: .leading)
            Spacer(minLength: 0)
            if point.hasPrecipitation || point.precipitationProbability >= 30 {
                Text(precipitationText(point))
                    .font(.caption)
                    .foregroundStyle(.cyan)
            }
        }
        .padding(.vertical, 8)
        .background(point.hasPrecipitation ? Color.cyan.opacity(0.10) : Color.clear)
    }

    private func precipitationText(_ point: HourlyPoint) -> String {
        var parts: [String] = []
        if point.isSnow {
            parts.append(point.snowfall > 0
                ? String(format: "雪 %.1fcm", point.snowfall) : "有雪")
        } else if point.isRain {
            parts.append(point.precipitation > 0
                ? String(format: "雨 %.1fmm", point.precipitation) : "有雨")
        }
        parts.append("概率\(point.precipitationProbability)%")
        return parts.joined(separator: " · ")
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
