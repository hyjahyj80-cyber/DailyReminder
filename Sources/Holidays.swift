import Foundation
import UserNotifications

// MARK: - 重要日期（节日）

struct Holiday: Identifiable {
    let name: String
    let date: Date          // 北京时间当天 0 点
    let blessing: String
    var id: String { "\(name)-\(Int(date.timeIntervalSince1970))" }

    /// 距今天数（0 = 今天）
    func daysFromToday(now: Date = Date()) -> Int {
        let calendar = WeatherDates.calendar
        let today = calendar.startOfDay(for: now)
        let day = calendar.startOfDay(for: date)
        return calendar.dateComponents([.day], from: today, to: day).day ?? 0
    }

    func countdownText(now: Date = Date()) -> String {
        switch daysFromToday(now: now) {
        case ..<0: return "已过"
        case 0: return "就是今天"
        case 1: return "明天"
        case 2: return "后天"
        case let days: return "\(days)天后"
        }
    }

    var dateText: String {
        WeatherDates.monthDay(date) + " " + WeatherDates.shortWeekday(date)
    }
}

enum HolidayCalendar {
    /// 公历固定节日：(月, 日, 名称, 祝福)
    private static let fixed: [(Int, Int, String, String)] = [
        (1, 1, "元旦", "新年新气象，祝你今年顺顺利利，钱包鼓鼓。"),
        (2, 4, "立春", "立春到，万物复苏，咬口春饼迎春天。"),
        (2, 14, "情人节", "有情人终成眷属，没对象的今年也抓紧。"),
        (3, 8, "妇女节", "祝天下女同胞节日快乐，越来越漂亮。"),
        (3, 12, "植树节", "种棵树，留片绿，来年乘凉有地方。"),
        (3, 15, "消费者权益日", "买东西擦亮眼，假货坑人咱不惯着。"),
        (4, 1, "愚人节", "今天开玩笑别过火，小心挨揍。"),
        (4, 22, "地球日", "地球就一个，省点水电，少用塑料袋。"),
        (4, 23, "读书日", "翻几页书，脑子越用越灵光。"),
        (5, 1, "劳动节", "劳动最光荣，今天好好歇歇。"),
        (5, 4, "青年节", "年轻就是本钱，趁年轻多闯闯。"),
        (5, 12, "护士节", "白衣天使辛苦了，祝护士们节日快乐。"),
        (6, 1, "儿童节", "大朋友小朋友都快乐，今天可以幼稚一点。"),
        (6, 21, "夏至", "夏至到，白天最长，吃碗凉面解解暑。"),
        (6, 26, "禁毒日", "珍爱生命，远离毒品，这条线碰不得。"),
        (7, 1, "建党节", "不忘初心，日子越过越红火。"),
        (8, 1, "建军节", "致敬最可爱的人，祝军人节日快乐。"),
        (8, 19, "医师节", "救死扶伤不容易，祝医生们节日快乐。"),
        (9, 10, "教师节", "一日为师终身为父，祝老师们节日快乐。"),
        (9, 23, "农民丰收节", "秋分丰收，粮食满仓，农民伯伯辛苦了。"),
        (10, 1, "国庆节", "祖国生日快乐，假期好好玩，注意安全。"),
        (10, 24, "程序员节", "代码少出bug，头发多留几根。"),
        (10, 31, "万圣节", "不给糖就捣蛋，今晚装神弄鬼乐一乐。"),
        (11, 8, "记者节", "跑新闻不容易，祝记者们节日快乐。"),
        (11, 9, "消防日", "火警119记牢，家里别堆易燃物。"),
        (11, 11, "双十一", "购物车悠着点，别买完吃土。"),
        (12, 12, "双十二", "双十一没买够的，今天补上，钱包悠着点。"),
        (12, 13, "国家公祭日", "勿忘国耻，缅怀先烈，珍惜和平。"),
        (12, 21, "冬至", "冬至大如年，吃顿饺子不冻耳朵。"),
        (12, 24, "平安夜", "平平安安，苹果吃起来。"),
        (12, 25, "圣诞节", "圣诞快乐，愿你想要的都到手。"),
        (12, 31, "跨年夜", "今晚跨年，明年更好，提前祝你新年快乐。")
    ]

    /// 农历节日：(农历月, 农历日, 名称, 祝福)；除夕单独算（春节前一天）
    private static let lunar: [(Int, Int, String, String)] = [
        (1, 1, "春节", "新春快乐，恭喜发财，红包拿来。"),
        (1, 15, "元宵节", "吃汤圆，赏花灯，团团圆圆。"),
        (5, 5, "端午节", "吃粽子，赛龙舟，端午安康。"),
        (7, 7, "七夕", "牛郎织女相会，祝有情人甜甜蜜蜜。"),
        (8, 15, "中秋节", "月圆人团圆，吃块月饼赏月亮。"),
        (9, 9, "重阳节", "登高望远，祝老人健康长寿。"),
        (12, 8, "腊八节", "喝碗腊八粥，过了腊八就是年。"),
        (12, 23, "小年", "小年到，扫尘土，准备过年了。")
    ]

    /// 从 from 起未来 days 天内的全部节日（含今天），按日期排序
    static func upcoming(from: Date = Date(), withinDays: Int = 370) -> [Holiday] {
        let calendar = WeatherDates.calendar
        let today = calendar.startOfDay(for: from)
        guard let end = calendar.date(byAdding: .day, value: withinDays, to: today) else {
            return []
        }
        var result: [Holiday] = []

        // 公历固定节日 + 清明（近似 4 月 5 日）+ 母亲节/父亲节
        let startYear = calendar.component(.year, from: today)
        for year in (startYear - 1)...(startYear + 2) {
            for (month, day, name, blessing) in fixed {
                if let date = calendar.date(from: DateComponents(
                    year: year, month: month, day: day)) {
                    result.append(Holiday(name: name, date: date, blessing: blessing))
                }
            }
            if let qingming = calendar.date(from: DateComponents(
                year: year, month: 4, day: 5)) {
                result.append(Holiday(name: "清明节", date: qingming,
                                      blessing: "清明时节，缅怀先人，珍惜眼前人。"))
            }
            // 母亲节：5 月第 2 个周日；父亲节：6 月第 3 个周日
            if let mothers = nthWeekday(year: year, month: 5, weekday: 1, nth: 2) {
                result.append(Holiday(name: "母亲节", date: mothers,
                                      blessing: "妈妈辛苦了，今天给她打个电话说句暖心话。"))
            }
            if let fathers = nthWeekday(year: year, month: 6, weekday: 1, nth: 3) {
                result.append(Holiday(name: "父亲节", date: fathers,
                                      blessing: "爸爸辛苦了，今天陪他喝一杯聊聊天。"))
            }
            // 感恩节：11 月第 4 个周四（weekday 5 = 周四）
            if let thanksgiving = nthWeekday(year: year, month: 11, weekday: 5, nth: 4) {
                result.append(Holiday(name: "感恩节", date: thanksgiving,
                                      blessing: "感恩身边的人，今天说句谢谢不丢人。"))
            }
        }

        // 农历节日：逐日扫描，用农历历法比对月日（跳过闰月）
        var chinese = Calendar(identifier: .chinese)
        chinese.timeZone = WeatherDates.timeZone
        chinese.locale = Locale(identifier: "zh_CN")
        var lastLunarDate: [String: Date] = [:]  // 闰月会重复同一农历月日，60天内同名只取第一次
        var cursor = calendar.date(byAdding: .day, value: -2, to: today) ?? today
        let scanEnd = calendar.date(byAdding: .day, value: 2, to: end) ?? end
        while cursor <= scanEnd {
            let parts = chinese.dateComponents([.month, .day], from: cursor)
            if let month = parts.month, let day = parts.day {
                for (lunarMonth, lunarDay, name, blessing) in lunar
                where lunarMonth == month && lunarDay == day {
                    let date = calendar.startOfDay(for: cursor)
                    if let last = lastLunarDate[name], date.timeIntervalSince(last) < 60 * 86400 {
                        continue
                    }
                    lastLunarDate[name] = date
                    result.append(Holiday(name: name, date: date, blessing: blessing))
                }
                // 除夕 = 春节（农历正月初一）前一天
                if month == 1 && day == 1,
                   let eve = calendar.date(byAdding: .day, value: -1, to: cursor) {
                    let eveDate = calendar.startOfDay(for: eve)
                    if lastLunarDate["除夕"].map({ eveDate.timeIntervalSince($0) >= 60 * 86400 }) ?? true {
                        lastLunarDate["除夕"] = eveDate
                        result.append(Holiday(name: "除夕", date: eveDate,
                                              blessing: "除夕守岁，年夜饭吃好，红包发起来。"))
                    }
                }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }

        // 去重（同名同日）+ 只留范围内 + 排序
        var seen = Set<String>()
        return result
            .filter { $0.date >= today && $0.date <= end }
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.date < $1.date }
    }

    /// 某年某月第 nth 个星期 weekday（1 = 周日）
    private static func nthWeekday(year: Int, month: Int, weekday: Int, nth: Int) -> Date? {
        let calendar = WeatherDates.calendar
        guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1))
        else { return nil }
        let firstWeekday = calendar.component(.weekday, from: first)
        let offset = (weekday - firstWeekday + 7) % 7 + (nth - 1) * 7
        return calendar.date(byAdding: .day, value: offset, to: first)
    }
}

// MARK: - 节日通知排期

enum HolidayNotifier {
    static let enabledKey = "holiday.enabled"
    static let advanceDaysKey = "holiday.advanceDays"
    private static let identifierPrefix = "holiday-"

    /// 打开 App / 改设置时调用：清掉旧的节日通知，按当前设置重排未来一年
    static func refresh() async {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [enabledKey: true, advanceDaysKey: 0])
        let center = UNUserNotificationCenter.current()

        let pending = await center.pendingNotificationRequests()
        let oldIds = pending.map(\.identifier).filter { $0.hasPrefix(identifierPrefix) }
        if !oldIds.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: oldIds)
        }
        guard defaults.bool(forKey: enabledKey) else { return }

        var settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            settings = await center.notificationSettings()
        }
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        default:
            return
        }

        let advance = min(7, max(0, defaults.integer(forKey: advanceDaysKey)))
        let calendar = WeatherDates.calendar
        let now = Date()
        for holiday in HolidayCalendar.upcoming(from: now, withinDays: 370) {
            guard let remindDay = calendar.date(
                    byAdding: .day, value: -advance, to: holiday.date),
                  let fireDate = calendar.date(
                    bySettingHour: 8, minute: 0, second: 0, of: remindDay),
                  fireDate > now
            else { continue }

            let content = UNMutableNotificationContent()
            if advance == 0 {
                content.title = "今天是\(holiday.name)"
                content.body = holiday.blessing
            } else {
                content.title = "\(holiday.name)快到了"
                content.body = "还有\(advance)天（\(WeatherDates.monthDay(holiday.date))），"
                    + holiday.blessing
            }
            content.sound = .default

            var components = calendar.dateComponents(
                [.year, .month, .day, .hour, .minute, .second], from: fireDate)
            components.calendar = calendar
            components.timeZone = WeatherDates.timeZone
            let request = UNNotificationRequest(
                identifier: identifierPrefix + holiday.id,
                content: content,
                trigger: UNCalendarNotificationTrigger(
                    dateMatching: components, repeats: false))
            try? await center.add(request)
        }
    }
}
