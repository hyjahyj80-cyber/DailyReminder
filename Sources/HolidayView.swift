import SwiftUI

// MARK: - 重要日期页（底部 tab：天气 / 重要日期 / 社交 / 设置）

struct HolidayView: View {
    @State private var holidays: [Holiday] = HolidayCalendar.upcoming(withinDays: 365)

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackgroundView()

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("重要日期")
                            .font(.system(size: 34, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)

                        if let next = holidays.first {
                            nextHolidayCard(next)
                        }

                        listCard

                        Text("节日当天早上 8 点提醒，在「设置 → 重要日期提醒」里可改提前天数")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .padding(24)
                    .frame(maxWidth: 600, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
            }
            .navigationBarHidden(true)
        }
        .tint(.cyan)
        .onAppear {
            // 每次切到本页重算，避免跨天后倒计时不更新
            holidays = HolidayCalendar.upcoming(withinDays: 365)
        }
    }

    private func nextHolidayCard(_ holiday: Holiday) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(holiday.daysFromToday() == 0 ? "今天的重要日期" : "最近的重要日期",
                  systemImage: "gift.fill")
                .font(.headline)
                .foregroundStyle(.cyan)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(holiday.name)
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
                Text(holiday.countdownText())
                    .font(.title3.weight(.bold))
                    .foregroundStyle(holiday.daysFromToday() == 0 ? .orange : .cyan)
            }
            Text(holiday.dateText)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.7))
            Text(holiday.blessing)
                .font(.body)
                .foregroundStyle(.white.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 24))
        .overlay(
            RoundedRectangle(cornerRadius: 24)
                .stroke(holiday.daysFromToday() == 0
                        ? Color.orange.opacity(0.6) : Color.cyan.opacity(0.35),
                        lineWidth: 1)
        )
    }

    private var listCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("未来一年", systemImage: "calendar")
                .font(.headline)
                .foregroundStyle(.cyan)
                .padding(.bottom, 6)

            if holidays.isEmpty {
                Text("暂无节日数据")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))
            } else {
                ForEach(holidays) { holiday in
                    holidayRow(holiday)
                    if holiday.id != holidays.last?.id {
                        Divider().overlay(.white.opacity(0.08))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
    }

    private func holidayRow(_ holiday: Holiday) -> some View {
        let isToday = holiday.daysFromToday() == 0
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(holiday.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isToday ? .orange : .white)
                Text(holiday.dateText)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer(minLength: 0)
            Text(holiday.countdownText())
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isToday ? .orange : .cyan)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, isToday ? 10 : 0)
        .background(isToday ? Color.orange.opacity(0.15) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 12))
    }
}
