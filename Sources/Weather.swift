import Foundation
import CoreLocation

/// 天气地点：实时位置或回退的怀来
struct WeatherPlace: Sendable {
    let name: String
    let latitude: Double
    let longitude: Double
    let isCurrentLocation: Bool

    static let fallback = WeatherPlace(
        name: "怀来", latitude: 40.404, longitude: 115.51,
        isCurrentLocation: false)
}

struct WeatherSnapshot: Codable, Sendable {
    let fetchedAt: Date
    var placeName: String = WeatherPlace.fallback.name
    var latitude: Double = WeatherPlace.fallback.latitude
    var longitude: Double = WeatherPlace.fallback.longitude
    let temperature: Double
    let weatherCode: Int
    let windSpeed: Double
    let days: [ForecastDay]
    var hours: [HourlyPoint] = []

    enum CodingKeys: String, CodingKey {
        case fetchedAt, placeName, latitude, longitude, temperature, weatherCode, windSpeed, days, hours
    }

    init(fetchedAt: Date, place: WeatherPlace = .fallback,
         temperature: Double, weatherCode: Int,
         windSpeed: Double, days: [ForecastDay], hours: [HourlyPoint] = []) {
        self.fetchedAt = fetchedAt
        self.placeName = place.name
        self.latitude = place.latitude
        self.longitude = place.longitude
        self.temperature = temperature
        self.weatherCode = weatherCode
        self.windSpeed = windSpeed
        self.days = days
        self.hours = hours
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fetchedAt = try c.decode(Date.self, forKey: .fetchedAt)
        // 旧缓存没有地点字段，默认怀来
        placeName = try c.decodeIfPresent(String.self, forKey: .placeName)
            ?? WeatherPlace.fallback.name
        latitude = try c.decodeIfPresent(Double.self, forKey: .latitude)
            ?? WeatherPlace.fallback.latitude
        longitude = try c.decodeIfPresent(Double.self, forKey: .longitude)
            ?? WeatherPlace.fallback.longitude
        temperature = try c.decode(Double.self, forKey: .temperature)
        weatherCode = try c.decode(Int.self, forKey: .weatherCode)
        windSpeed = try c.decode(Double.self, forKey: .windSpeed)
        days = try c.decode([ForecastDay].self, forKey: .days)
        hours = try c.decodeIfPresent([HourlyPoint].self, forKey: .hours) ?? []
    }
}

struct HourlyPoint: Codable, Sendable, Identifiable {
    let date: Date
    let temperature: Double
    let weatherCode: Int
    let precipitationProbability: Int
    let precipitation: Double
    let snowfall: Double
    var id: Date { date }
    var hour: Int { WeatherDates.calendar.component(.hour, from: date) }
    var isSnow: Bool {
        snowfall > 0 || [71, 73, 75, 77, 85, 86].contains(weatherCode)
    }
    var isRain: Bool {
        !isSnow && (precipitation > 0 ||
            [51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 99].contains(weatherCode))
    }
    var hasPrecipitation: Bool { isSnow || isRain }
}

struct ForecastDay: Codable, Sendable {
    let date: Date
    let weatherCode: Int
    let maximum: Double
    let minimum: Double
    var windMaximum: Double? = nil
    var precipitationProbabilityMax: Int? = nil
}

enum WeatherService {
    static func fetch(place: WeatherPlace = .fallback) async throws -> WeatherSnapshot {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(place.latitude)),
            URLQueryItem(name: "longitude", value: String(place.longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code,wind_speed_10m"),
            URLQueryItem(name: "daily", value: "weather_code,temperature_2m_max,temperature_2m_min,wind_speed_10m_max,precipitation_probability_max"),
            URLQueryItem(name: "hourly", value: "temperature_2m,weather_code,precipitation_probability,precipitation,snowfall"),
            URLQueryItem(name: "timezone", value: "Asia/Shanghai"),
            URLQueryItem(name: "forecast_days", value: "8")
        ]
        guard let endpoint = components.url else { throw WeatherError.invalidResponse }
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
                minimum: daily.minimum[index],
                windMaximum: daily.windMaximum?[safe: index] ?? nil,
                precipitationProbabilityMax: daily.precipitationProbabilityMax?[safe: index] ?? nil
            )
        }
        var hours: [HourlyPoint] = []
        if let hourly = result.hourly {
            for index in hourly.time.indices {
                guard let date = WeatherDates.parseHourly(hourly.time[index]) else { continue }
                hours.append(HourlyPoint(
                    date: date,
                    temperature: hourly.temperature[safe: index] ?? 0,
                    weatherCode: hourly.weatherCode[safe: index] ?? 0,
                    precipitationProbability: (hourly.precipitationProbability?[safe: index] ?? nil) ?? 0,
                    precipitation: hourly.precipitation[safe: index] ?? 0,
                    snowfall: hourly.snowfall[safe: index] ?? 0
                ))
            }
        }
        return WeatherSnapshot(
            fetchedAt: Date(),
            place: place,
            temperature: result.current.temperature,
            weatherCode: result.current.weatherCode,
            windSpeed: result.current.windSpeed,
            days: days,
            hours: hours
        )
    }

    private struct APIResponse: Decodable {
        let current: Current
        let daily: Daily
        let hourly: Hourly?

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
            let windMaximum: [Double?]?
            let precipitationProbabilityMax: [Int?]?

            enum CodingKeys: String, CodingKey {
                case time
                case weatherCode = "weather_code"
                case maximum = "temperature_2m_max"
                case minimum = "temperature_2m_min"
                case windMaximum = "wind_speed_10m_max"
                case precipitationProbabilityMax = "precipitation_probability_max"
            }
        }

        struct Hourly: Decodable {
            let time: [String]
            let temperature: [Double]
            let weatherCode: [Int]
            let precipitationProbability: [Int?]?
            let precipitation: [Double]
            let snowfall: [Double]

            enum CodingKeys: String, CodingKey {
                case time
                case temperature = "temperature_2m"
                case weatherCode = "weather_code"
                case precipitationProbability = "precipitation_probability"
                case precipitation
                case snowfall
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

    static func parseHourly(_ text: String) -> Date? {
        // 形如 2026-12-26T14:00（北京时间）
        let halves = text.split(separator: "T")
        guard halves.count == 2,
              let day = parse(String(halves[0])),
              let hour = Int(halves[1].prefix(2)) else { return nil }
        return calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day)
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


extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - 降水时段总结

enum PrecipitationSummary {
    static func hours(in snapshot: WeatherSnapshot, for day: ForecastDay) -> [HourlyPoint] {
        snapshot.hours
            .filter { WeatherDates.calendar.isDate($0.date, inSameDayAs: day.date) }
            .sorted { $0.date < $1.date }
    }

    static func text(for hours: [HourlyPoint]) -> String {
        let wet = hours.filter { $0.hasPrecipitation }
        guard !wet.isEmpty else { return "全天无降水" }
        var parts: [String] = []
        var start = wet[0]
        var previous = wet[0]
        func flush() {
            let label = WeatherCondition.description(start.weatherCode)
            if start.hour == previous.hour {
                parts.append("\(start.hour)时有\(label)")
            } else {
                parts.append("\(start.hour)时-\(previous.hour + 1)时有\(label)")
            }
        }
        for point in wet.dropFirst() {
            if point.hour == previous.hour + 1 && point.isSnow == start.isSnow {
                previous = point
            } else {
                flush()
                start = point
                previous = point
            }
        }
        flush()
        return parts.joined(separator: "，")
    }
}

// MARK: - 穿衣建议

enum ClothingAdvice {
    static func text(maximum: Double, minimum: Double, wind: Double?,
                     precipitationProbability: Int?, weatherCode: Int) -> String {
        var items: [String] = []
        switch minimum {
        case ..<(-10): items.append("长款羽绒服、棉裤、帽子手套围巾全上")
        case -10..<0: items.append("羽绒服加保暖内衣，戴帽子手套")
        case 0..<8: items.append("厚外套或薄羽绒服")
        case 8..<16: items.append("外套加长袖")
        case 16..<24: items.append("长袖或薄外套")
        default: items.append("短袖，注意防晒补水")
        }
        if maximum - minimum >= 12 {
            items.append("昼夜温差大，方便穿脱")
        }
        if let wind = wind, wind >= 30 {
            items.append("风大，穿防风外套")
        }
        let snowy = [71, 73, 75, 77, 85, 86].contains(weatherCode)
        let rainy = [51, 53, 55, 61, 63, 65, 80, 81, 82, 95].contains(weatherCode)
        if snowy {
            items.append("有雪，穿防滑保暖鞋")
        } else if rainy || (precipitationProbability ?? 0) >= 50 {
            items.append("记得带伞")
        }
        return items.joined(separator: "；") + "。"
    }

    static func text(for day: ForecastDay) -> String {
        text(maximum: day.maximum, minimum: day.minimum, wind: day.windMaximum,
             precipitationProbability: day.precipitationProbabilityMax,
             weatherCode: day.weatherCode)
    }
}

// MARK: - 实时位置（打开 App 取一次，手动刷新再取，不持续定位）

@MainActor
final class LocationProvider: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<WeatherPlace?, Never>?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    /// 成功返回带县/市名的地点；拒绝权限、定位失败或超时返回 nil（调用方回退怀来）
    func currentPlace() async -> WeatherPlace? {
        guard CLLocationManager.locationServicesEnabled() else { return nil }
        switch manager.authorizationStatus {
        case .denied, .restricted:
            return nil
        default:
            break
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            if manager.authorizationStatus == .notDetermined {
                manager.requestWhenInUseAuthorization()
            } else {
                manager.requestLocation()
            }
            // 超时兜底，避免一直等
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                self?.finish(nil)
            }
        }
    }

    private func finish(_ place: WeatherPlace?) {
        guard let continuation = continuation else { return }
        self.continuation = nil
        continuation.resume(returning: place)
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            switch manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways:
                if self.continuation != nil { manager.requestLocation() }
            case .denied, .restricted:
                self.finish(nil)
            default:
                break
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else {
            Task { @MainActor in self.finish(nil) }
            return
        }
        Task { @MainActor in
            let placemarks = try? await CLGeocoder().reverseGeocodeLocation(
                location, preferredLocale: Locale(identifier: "zh_CN"))
            let mark = placemarks?.first
            // 中国地址：subLocality 多为县/区（如涿鹿县），locality 为市
            let name = mark?.subLocality ?? mark?.locality
                ?? mark?.administrativeArea ?? "当前位置"
            self.finish(WeatherPlace(
                name: name,
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                isCurrentLocation: true))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didFailWithError error: Error) {
        // locationUnknown 是暂时拿不到，等超时兜底；其余直接失败回退
        if let clError = error as? CLError, clError.code == .locationUnknown {
            return
        }
        Task { @MainActor in self.finish(nil) }
    }
}
