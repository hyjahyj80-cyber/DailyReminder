import SwiftUI
import UIKit

@MainActor
struct ContentView: View {
    @StateObject private var model = ReminderModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.06, green: 0.10, blue: 0.19), .black],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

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
        .task { await model.activate() }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                Task { await model.activate() }
            }
        }
    }

    private var header: some View {
        HStack {
            Text("每日提醒")
                .font(.headline)
                .foregroundStyle(.white.opacity(0.7))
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
}
