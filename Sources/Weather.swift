import Foundation

struct WeatherSnapshot: Codable, Sendable {
    let fetchedAt: Date
    let temperature: Double
    let weatherCode: Int
    let windSpeed: Double
    let days: [ForecastDay]
}

struct ForecastDay: Codable, Sendable {
    let date: Date
    let weatherCode: Int
    let maximum: Double
    let minimum: Double
}

enum WeatherService {
    private static let endpoint = URL(string: "https://api.open-meteo.com/v1/forecast?latitude=40.404&longitude=115.51&current=temperature_2m,weather_code,wind_speed_10m&daily=weather_code,temperature_2m_max,temperature_2m_min&timezone=Asia%2FShanghai&forecast_days=8")!

    static func fetch() async throws -> WeatherSnapshot {
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 25
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw WeatherError.invalidResponse
        }
        let result = try JSONDecoder().decode(APIResponse.self, from: data)
        let daily = result.daily
        let count = daily.time.count
        guard count > 0,
              daily.weatherCode.count == count,
              daily.maximum.count == count,
              daily.minimum.count == count,
              result.current.temperature.isFinite,
              result.current.windSpeed.isFinite else {
            throw WeatherError.invalidData
        }
        let days = try (0..<count).map { index -> ForecastDay in
            guard let date = WeatherDates.parse(daily.time[index]),
                  daily.maximum[index].isFinite,
                  daily.minimum[index].isFinite else {
                throw WeatherError.invalidData
            }
            return ForecastDay(
                date: date,
                weatherCode: daily.weatherCode[index],
                maximum: daily.maximum[index],
                minimum: daily.minimum[index]
            )
        }
        return WeatherSnapshot(
            fetchedAt: Date(),
            temperature: result.current.temperature,
            weatherCode: result.current.weatherCode,
            windSpeed: result.current.windSpeed,
            days: days
        )
    }

    private struct APIResponse: Decodable {
        let current: Current
        let daily: Daily

        struct Current: Decodable {
            let temperature: Double
            let weatherCode: Int
            let windSpeed: Double

            enum CodingKeys: String, CodingKey {
                case temperature = "temperature_2m"
                case weatherCode = "weather_code"
                case windSpeed = "wind_speed_10m"
            }
        }

        struct Daily: Decodable {
            let time: [String]
            let weatherCode: [Int]
            let maximum: [Double]
            let minimum: [Double]

            enum CodingKeys: String, CodingKey {
                case time
                case weatherCode = "weather_code"
                case maximum = "temperature_2m_max"
                case minimum = "temperature_2m_min"
            }
        }
    }
}

enum WeatherError: Error {
    case invalidResponse
    case invalidData
}

enum WeatherDates {
    static let timeZone = TimeZone(identifier: "Asia/Shanghai")!

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "zh_CN")
        calendar.timeZone = timeZone
        return calendar
    }

    static func parse(_ text: String) -> Date? {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(
            year: parts[0], month: parts[1], day: parts[2]
        ))
    }

    static func dateOnly(_ date: Date) -> String {
        format(date, pattern: "yyyy年M月d日")
    }

    static func weekday(_ date: Date) -> String {
        format(date, pattern: "EEEE")
    }

    static func fullDate(_ date: Date) -> String {
        format(date, pattern: "yyyy年M月d日 EEEE")
    }

    static func updatedAt(_ date: Date) -> String {
        format(date, pattern: "M月d日 HH:mm")
    }

    static func monthDay(_ date: Date) -> String {
        format(date, pattern: "M月d日")
    }

    static func shortWeekday(_ date: Date) -> String {
        format(date, pattern: "EEE")
    }

    private static func format(_ date: Date, pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}

enum WeatherText {
    static func temperature(_ value: Double) -> String {
        value.formatted(
            .number.locale(Locale(identifier: "zh_CN")).precision(.fractionLength(0))
        ) + "°C"
    }

    // 语音播报用：-15 读作「零下15度」
    static func spokenTemperature(_ value: Double) -> String {
        let rounded = Int(value.rounded())
        if rounded < 0 {
            return "零下\(-rounded)度"
        }
        return "\(rounded)度"
    }
}

enum WeatherCondition {
    static func description(_ code: Int) -> String {
        switch code {
        case 0: return "晴"
        case 1, 2: return "多云"
        case 3: return "阴"
        case 45, 48: return "雾"
        case 51, 53, 55: return "毛毛雨"
        case 56, 57: return "冻毛毛雨"
        case 61: return "小雨"
        case 63: return "中雨"
        case 65: return "大雨"
        case 66, 67: return "冻雨"
        case 71: return "小雪"
        case 73: return "中雪"
        case 75: return "大雪"
        case 77: return "雪粒"
        case 80, 81, 82: return "阵雨"
        case 85, 86: return "阵雪"
        case 95: return "雷阵雨"
        case 96, 99: return "雷阵雨伴冰雹"
        default: return "未知天气"
        }
    }

    static func symbol(_ code: Int) -> String {
        switch code {
        case 0: return "sun.max.fill"
        case 1, 2: return "cloud.sun.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51, 53, 55, 56, 57: return "cloud.drizzle.fill"
        case 61, 63, 65, 66, 67, 80, 81, 82: return "cloud.rain.fill"
        case 71, 73, 75, 77, 85, 86: return "cloud.snow.fill"
        case 95, 96, 99: return "cloud.bolt.rain.fill"
        default: return "cloud.fill"
        }
    }
}
