import SwiftUI
import UIKit
import CoreLocation
import MapKit

// MARK: - 美食页（底部 tab：天气 / 日期 / 美食 / 社交 / 设置）
// 数据源：Apple MapKit 本地搜索为主（店名/地址/电话/类别），
// OpenStreetMap Overpass 补充兜底。评分、开店年份没有免费数据源，不显示。

struct FoodPlace: Identifiable {
    let id: String
    let name: String
    let category: String
    let address: String?
    let phone: String?
    let latitude: Double
    let longitude: Double
    let distance: Double  // 米

    var distanceText: String {
        if distance < 1000 {
            return "\(Int(distance.rounded()))米"
        }
        return String(format: "%.1f公里", distance / 1000)
    }

    var detailText: String? {
        let parts = [address, phone].compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

enum FoodService {
    /// 查 place 附近 10 公里餐饮：MapKit 多关键词合并去重，再用 Overpass 补充，
    /// 有多少家推荐多少家，不设上限。按距离从近到远排序。
    /// MapKit 全失败且 Overpass 也失败时抛错。
    static func fetchNearby(place: WeatherPlace) async throws -> [FoodPlace] {
        var places: [FoodPlace] = []
        var mapKitFailed = false
        do {
            places = try await fetchFromMapKit(place: place)
        } catch {
            mapKitFailed = true
        }
        if let extra = try? await fetchFromOverpass(place: place) {
            let known = Set(places.map { $0.name })
            places += extra.filter { !known.contains($0.name) }
        } else if places.isEmpty && mapKitFailed {
            throw FoodError.invalidResponse
        }
        return places.sorted { $0.distance < $1.distance }
    }

    // MARK: MapKit

    private static func fetchFromMapKit(place: WeatherPlace) async throws -> [FoodPlace] {
        let origin = CLLocation(latitude: place.latitude, longitude: place.longitude)
        var merged: [FoodPlace] = []
        var seen = Set<String>()
        var lastError: Error?

        // 6 个关键词各搜 10 公里一遍合并去重，有多少家收多少家，不设上限
        for keyword in ["餐厅", "饭店", "小吃", "面馆", "烧烤", "咖啡"] {
            do {
                let items = try await searchMapKit(
                    keyword: keyword, place: place, radiusMeters: 10000)
                for item in items {
                    guard let food = foodPlace(from: item, origin: origin),
                          food.distance <= 10000,
                          !seen.contains(food.name) else { continue }
                    seen.insert(food.name)
                    merged.append(food)
                }
            } catch {
                lastError = error
            }
        }

        if merged.isEmpty, let lastError = lastError {
            throw lastError
        }
        return merged
    }

    private static func searchMapKit(keyword: String, place: WeatherPlace,
                                     radiusMeters: Double) async throws -> [MKMapItem] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = keyword
        request.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(
                latitude: place.latitude, longitude: place.longitude),
            latitudinalMeters: radiusMeters * 2,
            longitudinalMeters: radiusMeters * 2)
        request.pointOfInterestFilter = MKPointOfInterestFilter(including: [
            .restaurant, .cafe, .bakery, .brewery, .winery, .foodMarket
        ])
        request.resultTypes = [.pointOfInterest]
        let response = try await MKLocalSearch(request: request).start()
        return response.mapItems
    }

    private static func foodPlace(from item: MKMapItem, origin: CLLocation) -> FoodPlace? {
        guard let rawName = item.name else { return nil }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let coordinate = item.placemark.coordinate
        let distance = origin.distance(
            from: CLLocation(latitude: coordinate.latitude,
                             longitude: coordinate.longitude))
        return FoodPlace(
            id: "mk-\(name)-\(coordinate.latitude)-\(coordinate.longitude)",
            name: name,
            category: categoryText(item.pointOfInterestCategory),
            address: addressText(item.placemark),
            phone: item.phoneNumber,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            distance: distance)
    }

    private static func categoryText(_ category: MKPointOfInterestCategory?) -> String {
        switch category {
        case .restaurant: return "餐厅"
        case .cafe: return "咖啡"
        case .bakery: return "面包房"
        case .brewery: return "啤酒馆"
        case .winery: return "酒庄"
        case .foodMarket: return "食品市场"
        case .nightlife: return "夜生活"
        default: return "餐饮"
        }
    }

    private static func addressText(_ placemark: MKPlacemark) -> String? {
        let parts = [placemark.subLocality, placemark.thoroughfare,
                     placemark.subThoroughfare]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        if !parts.isEmpty {
            return parts.joined()
        }
        // title 形如「店名, 街道, 区, 市」，去掉店名那段
        if let title = placemark.title {
            let segments = title.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if segments.count > 1 {
                return segments.dropFirst().joined(separator: " ")
            }
        }
        return nil
    }

    // MARK: Overpass 兜底补充

    private static func fetchFromOverpass(place: WeatherPlace) async throws -> [FoodPlace] {
        let query = "[out:json];node[\"amenity\"~\"restaurant|fast_food|cafe\"]"
            + "(around:10000,\(place.latitude),\(place.longitude));out body;"
        guard let endpoint = URL(string: "https://overpass-api.de/api/interpreter") else {
            throw FoodError.invalidResponse
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("HuangHuangDailyReminder/2.1 (iOS)",
                         forHTTPHeaderField: "User-Agent")
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "-._~"))
        let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        request.httpBody = "data=\(encoded)".data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw FoodError.invalidResponse
        }
        let result = try JSONDecoder().decode(OverpassResponse.self, from: data)
        let origin = CLLocation(latitude: place.latitude, longitude: place.longitude)
        var seenNames = Set<String>()
        var places: [FoodPlace] = []
        for element in result.elements {
            guard let lat = element.lat, let lon = element.lon,
                  let rawName = element.tags?["name"] else { continue }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !seenNames.contains(name) else { continue }
            seenNames.insert(name)
            let distance = origin.distance(
                from: CLLocation(latitude: lat, longitude: lon))
            places.append(FoodPlace(
                id: "osm-\(element.id)",
                name: name,
                category: cuisineText(cuisine: element.tags?["cuisine"],
                                      amenity: element.tags?["amenity"]),
                address: nil,
                phone: element.tags?["phone"] ?? element.tags?["contact:phone"],
                latitude: lat, longitude: lon, distance: distance))
        }
        return places
    }

    private static func cuisineText(cuisine: String?, amenity: String?) -> String {
        if let cuisine = cuisine {
            // cuisine 可能是 "chinese;noodle" 这种多值，取第一个能认出来的
            let parts = cuisine
                .split(whereSeparator: { $0 == ";" || $0 == "," })
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            for part in parts {
                if let text = cuisineNames[part] { return text }
            }
        }
        switch amenity {
        case "cafe": return "咖啡"
        case "fast_food": return "快餐"
        default: return "餐饮"
        }
    }

    private static let cuisineNames: [String: String] = [
        "chinese": "中餐", "regional": "地方菜", "asian": "亚洲菜",
        "sichuan": "川菜", "cantonese": "粤菜", "hunan": "湘菜",
        "shandong": "鲁菜", "dongbei": "东北菜", "jiangsu": "苏菜",
        "noodle": "面馆", "noodles": "面馆", "ramen": "拉面",
        "dumpling": "饺子", "baozi": "包子", "porridge": "粥店",
        "barbecue": "烧烤", "bbq": "烧烤", "grill": "烧烤",
        "kebab": "烤串", "hotpot": "火锅", "hot_pot": "火锅",
        "cafe": "咖啡", "coffee_shop": "咖啡", "tea": "茶馆",
        "bubble_tea": "奶茶", "milk_tea": "奶茶",
        "bakery": "面包房", "dessert": "甜品", "ice_cream": "冰淇淋",
        "cake": "蛋糕", "breakfast": "早餐", "snack": "小吃",
        "street_food": "小吃", "fast_food": "快餐", "burger": "汉堡",
        "pizza": "披萨", "chicken": "炸鸡", "sandwich": "三明治",
        "seafood": "海鲜", "fish": "鱼馆", "meat": "肉馆",
        "steak": "牛排", "soup": "汤馆", "tofu": "豆腐",
        "vegetarian": "素食", "vegan": "素食", "halal": "清真",
        "muslim": "清真", "japanese": "日料", "sushi": "寿司",
        "korean": "韩餐", "western": "西餐", "italian": "意大利菜",
        "french": "法餐", "indian": "印度菜", "thai": "泰国菜",
        "vietnamese": "越南菜", "mexican": "墨西哥菜",
        "international": "融合菜", "salad": "沙拉"
    ]

    private struct OverpassResponse: Decodable {
        let elements: [Element]

        struct Element: Decodable {
            let id: Int64
            let lat: Double?
            let lon: Double?
            let tags: [String: String]?
        }
    }
}

enum FoodError: Error {
    case invalidResponse
}

@MainActor
final class FoodViewModel: ObservableObject {
    @Published private(set) var places: [FoodPlace] = []
    @Published private(set) var placeName = WeatherPlace.fallback.name
    @Published private(set) var isFallback = false
    @Published private(set) var fallbackNote: String? = nil
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String? = nil
    private(set) var hasLoaded = false

    private let locationProvider = LocationProvider()

    /// 今日推荐 5 家：按日期做种子，从最近的 20 家里确定性挑 5 家，
    /// 同一天结果不变，第二天换一批。展示时按距离排。
    var todayPicks: [FoodPlace] {
        guard !places.isEmpty else { return [] }
        let pool = Array(places.prefix(20))
        let parts = WeatherDates.calendar.dateComponents(
            [.year, .month, .day], from: Date())
        let seed = UInt64((parts.year ?? 2026) * 10000
            + (parts.month ?? 1) * 100 + (parts.day ?? 1))
        let ranked = pool.sorted {
            Self.hash(seed: seed, key: $0.id) < Self.hash(seed: seed, key: $1.id)
        }
        return Array(ranked.prefix(5)).sorted { $0.distance < $1.distance }
    }

    private static func hash(seed: UInt64, key: String) -> UInt64 {
        var value = seed &* 0x9e3779b97f4a7c15
        for byte in key.utf8 {
            value ^= UInt64(byte)
            value &*= 0x100000001b3
        }
        value ^= value >> 33
        value &*= 0xff51afd7ed558ccd
        value ^= value >> 33
        return value
    }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        var place = WeatherPlace.fallback
        isFallback = true
        let defaults = UserDefaults.standard
        defaults.register(defaults: ["location.useLive": true])
        if defaults.bool(forKey: "location.useLive") {
            if let current = await locationProvider.currentPlace() {
                place = current
                isFallback = false
                fallbackNote = nil
            } else {
                fallbackNote = "定位失败或未授权，显示怀来附近的美食。"
            }
        } else {
            fallbackNote = "实时定位已关闭，显示怀来附近的美食。可在设置里打开实时位置。"
        }
        placeName = place.name

        do {
            places = try await FoodService.fetchNearby(place: place)
            hasLoaded = true
        } catch let error as URLError where error.code == .timedOut {
            errorMessage = "查询超时了，下拉刷新或点重试再试一次。"
        } catch {
            errorMessage = "美食查询失败，请检查网络后重试。"
        }
    }
}

struct FoodView: View {
    @StateObject private var model = FoodViewModel()
    @State private var selectedPlace: FoodPlace?
    // 「抽一家」抽奖状态
    @State private var showDraw = false
    @State private var isDrawing = false
    @State private var drawDisplayPlace: FoodPlace?
    @State private var drawResult: FoodPlace?
    @State private var drawTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackgroundView()

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        header

                        if model.isLoading && model.places.isEmpty {
                            loadingCard
                        } else if let error = model.errorMessage,
                                  model.places.isEmpty {
                            errorCard(error)
                        } else if model.places.isEmpty && model.hasLoaded {
                            emptyCard
                        } else {
                            if !model.todayPicks.isEmpty {
                                todayPicksCard
                            }
                            listCard
                        }

                        Text("数据来自 Apple 地图和 OpenStreetMap，点卡片在地图里打开")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .padding(24)
                    .frame(maxWidth: 600, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .refreshable {
                    await model.load()
                }
            }
            .navigationBarHidden(true)
        }
        .tint(.orange)
        .sheet(isPresented: $showDraw) {
            drawSheet
                .presentationDetents([.fraction(0.65), .large])
        }
        .confirmationDialog(
            selectedPlace?.name ?? "打开地图",
            isPresented: Binding(
                get: { selectedPlace != nil },
                set: { if !$0 { selectedPlace = nil } }),
            presenting: selectedPlace
        ) { place in
            Button("苹果地图") { openInAppleMaps(place) }
            Button("高德地图") { openInAmap(place) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("用哪个地图打开？")
        }
        .task {
            if !model.hasLoaded {
                await model.load()
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                Text("附近美食")
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer(minLength: 12)
                Button {
                    startDraw()
                } label: {
                    Label("抽一家", systemImage: "die.face.5.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.orange, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.places.isEmpty || model.isLoading)
                .opacity(model.places.isEmpty || model.isLoading ? 0.4 : 1)
            }
            Label("\(model.placeName)周边 10 公里",
                  systemImage: model.isFallback
                    ? "mappin.and.ellipse" : "location.fill")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
            if let note = model.fallbackNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.orange.opacity(0.9))
            }
        }
    }

    private var loadingCard: some View {
        HStack(spacing: 12) {
            ProgressView()
                .tint(.orange)
            Text("正在找附近的馆子…")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
    }

    private func errorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("没查到", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
            Button {
                Task { await model.load() }
            } label: {
                Label("重试", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .tint(.orange)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
    }

    private var emptyCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("附近暂时没查到馆子", systemImage: "fork.knife")
                .font(.headline)
                .foregroundStyle(.orange)
            Text("周边没查到有名字的餐饮，下拉刷新再试试。")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
    }

    private var todayPicksCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("今日推荐", systemImage: "star.fill")
                .font(.headline)
                .foregroundStyle(.orange)
                .padding(.bottom, 6)

            ForEach(model.todayPicks) { place in
                foodRow(place, highlighted: true)
                if place.id != model.todayPicks.last?.id {
                    Divider().overlay(.white.opacity(0.08))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 24))
        .overlay(
            RoundedRectangle(cornerRadius: 24)
                .stroke(Color.orange.opacity(0.55), lineWidth: 1)
        )
    }

    private var listCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("附近 \(model.places.count) 家", systemImage: "fork.knife")
                .font(.headline)
                .foregroundStyle(.orange)
                .padding(.bottom, 6)

            ForEach(model.places) { place in
                foodRow(place, highlighted: false)
                if place.id != model.places.last?.id {
                    Divider().overlay(.white.opacity(0.08))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24))
    }

    private func foodRow(_ place: FoodPlace, highlighted: Bool) -> some View {
        Button {
            selectedPlace = place
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name)
                        .font(highlighted
                              ? .body.weight(.semibold)
                              : .subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.leading)
                    Text(place.category)
                        .font(.caption)
                        .foregroundStyle(.orange.opacity(0.9))
                    if let detail = place.detailText {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 0)
                Text(place.distanceText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.4))
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 抽一家（抽奖）

    /// 开始抽奖：店名快速滚动约 2 秒、逐渐减速，最后停在随机抽中的一家。
    private func startDraw() {
        let pool = model.places
        guard !pool.isEmpty else { return }
        drawTask?.cancel()
        showDraw = true
        isDrawing = true
        drawResult = nil
        drawDisplayPlace = pool.randomElement()
        guard let result = pool.randomElement() else { return }

        drawTask = Task { @MainActor in
            // 每一步的停顿：先快后慢，总时长约 1.8 秒
            let delays: [Double] = [0.04, 0.04, 0.04, 0.04, 0.04,
                                    0.06, 0.06, 0.06, 0.06,
                                    0.09, 0.09, 0.09,
                                    0.13, 0.13,
                                    0.18, 0.26, 0.36]
            let tick = UISelectionFeedbackGenerator()
            tick.prepare()
            for delay in delays {
                if Task.isCancelled { return }
                // 滚动时尽量不连着出现同一家
                var next = pool.randomElement()
                if pool.count > 1 {
                    while next?.id == drawDisplayPlace?.id {
                        next = pool.randomElement()
                    }
                }
                withAnimation(.easeInOut(duration: min(delay, 0.15))) {
                    drawDisplayPlace = next
                }
                tick.selectionChanged()
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            if Task.isCancelled { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                drawDisplayPlace = result
                drawResult = result
                isDrawing = false
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    private func closeDraw() {
        drawTask?.cancel()
        drawTask = nil
        isDrawing = false
        showDraw = false
    }

    private var drawSheet: some View {
        ZStack {
            AppBackgroundView()

            VStack(spacing: 18) {
                Label(isDrawing ? "正在抽…" : "抽中了！",
                      systemImage: "die.face.5.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)

                // 滚动中的店名 / 抽中的结果大卡
                VStack(spacing: 10) {
                    Text(drawDisplayPlace?.name ?? "…")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                        .frame(minHeight: 84)
                        .scaleEffect(isDrawing ? 0.96 : 1.0)

                    if let result = drawResult, !isDrawing {
                        Text("\(result.category) · \(result.distanceText)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                        if let detail = result.detailText {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.65))
                                .multilineTextAlignment(.center)
                        }
                    } else {
                        Text("附近 \(model.places.count) 家里随机抽一家")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(24)
                .background(.white.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 24))
                .overlay(
                    RoundedRectangle(cornerRadius: 24)
                        .stroke(Color.orange.opacity(isDrawing ? 0.3 : 0.7),
                                lineWidth: isDrawing ? 1 : 2)
                )

                if let result = drawResult, !isDrawing {
                    Button {
                        // 先关弹窗，再走现有的地图选择（苹果 / 高德）
                        closeDraw()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            selectedPlace = result
                        }
                    } label: {
                        Label("就这家，去导航", systemImage: "location.fill")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.orange,
                                        in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 12) {
                        Button {
                            startDraw()
                        } label: {
                            Label("再抽一次", systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)
                        .tint(.orange)

                        Button {
                            closeDraw()
                        } label: {
                            Text("关闭")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                    }
                } else {
                    Button {
                        closeDraw()
                    } label: {
                        Text("关闭")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }
            }
            .padding(24)
        }
        .onDisappear {
            // 下滑关掉弹窗时停掉滚动
            drawTask?.cancel()
            drawTask = nil
            isDrawing = false
        }
    }

    private func openInAppleMaps(_ place: FoodPlace) {
        var components = URLComponents()
        components.scheme = "maps"
        components.queryItems = [
            URLQueryItem(name: "q", value: place.name),
            URLQueryItem(name: "ll", value: "\(place.latitude),\(place.longitude)")
        ]
        if let url = components.url {
            UIApplication.shared.open(url)
        }
    }

    /// 高德地图路线规划。坐标直接传：苹果地图国内与高德同为火星坐标。
    /// 没装高德时 open 失败，回退苹果地图。
    private func openInAmap(_ place: FoodPlace) {
        var components = URLComponents()
        components.scheme = "iosamap"
        components.host = "path"
        components.queryItems = [
            URLQueryItem(name: "sourceApplication", value: "huanghuang"),
            URLQueryItem(name: "sid", value: ""),
            URLQueryItem(name: "slat", value: ""),
            URLQueryItem(name: "slon", value: ""),
            URLQueryItem(name: "sname", value: ""),
            URLQueryItem(name: "did", value: ""),
            URLQueryItem(name: "dlat", value: "\(place.latitude)"),
            URLQueryItem(name: "dlon", value: "\(place.longitude)"),
            URLQueryItem(name: "dname", value: place.name),
            URLQueryItem(name: "dev", value: "0"),
            URLQueryItem(name: "t", value: "0")
        ]
        guard let url = components.url else {
            openInAppleMaps(place)
            return
        }
        UIApplication.shared.open(url, options: [:]) { success in
            if !success {
                openInAppleMaps(place)
            }
        }
    }
}
