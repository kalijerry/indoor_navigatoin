import HPASSKit
import SwiftUI

// 采集模式的「已采路线」：后台「建图路线」页（/admin → 路线）那张按磁场一致性着色的路线图，手机上的只读版。
//
// 数据是云端建图导出的路线分段（GET /api/segments/<地图>，见 HPASSKit SurveySegmentExport）：
// 每段的原始位置 + 现在实际套的变换（手动摆过的用手动的，否则用自动对齐的）+ 建图时算好的评定。
// 这里不重算一致性，直接用导出里的颜色，所以看到的是「上次云端建图」时的样子；
// 新采的路线要等上传、云端重建（约 3～5 分钟）后才出现。手机上不能挪 / 删段，要改去后台。

// MARK: - 数据

/// /api/segments/<地图> 的 JSON（只解码手机要用的字段，后台加字段不影响）
struct SurveyRouteFile: Decodable {
    struct Transform: Decodable {
        var dx: Double?
        var dy: Double?
        var rotDeg: Double?
        var pivotX: Double?
        var pivotY: Double?
    }
    struct Verdict: Decodable {
        var grade: String
        var overlapM: Double?
        var residualUT: Double?
        var likelyWrong: Bool?
        var flat: Bool?
        var verifiableM: Double?
    }
    struct Segment: Decodable {
        var id: String
        var session: String
        var t0Ms: Int64
        var t1Ms: Int64
        var lengthM: Double
        /// [x cm, y cm, |B|, Bz, …]
        var raw: [[Double]]
        var current: Transform?
        var deleted: Bool?
        var verdict: Verdict
        var driftM: Double?
    }
    struct Thresholds: Decodable {
        var minOverlapM: Double?
    }
    var mapId: String?
    var builtMs: Int64?
    var thresholds: Thresholds?
    var segments: [Segment]
}

/// 一致性颜色（和后台一样：灰 = 没和别的路线重叠 / 验证不了，绿 = 对得上，黄 = 有点对不上，红 = 对不上）
enum RouteGrade: String, CaseIterable, Identifiable {
    case green, yellow, red, gray
    var id: String { rawValue }

    var color: Color {
        switch self {
        case .green: return DS.Palette.success
        case .yellow: return Color(uiColor: .systemYellow)
        case .red: return DS.Palette.danger
        case .gray: return DS.Palette.neutral
        }
    }

    var short: String {
        switch self {
        case .green: return "绿"
        case .yellow: return "黄"
        case .red: return "红"
        case .gray: return "灰"
        }
    }

    var title: String {
        switch self {
        case .green: return "对得上"
        case .yellow: return "有点对不上"
        case .red: return "对不上"
        case .gray: return "没验证（只走过一遍）"
        }
    }

    /// 「只看问题」时显示的颜色：黄、红要补走或去后台改，灰要再走一遍才能验证
    var isProblem: Bool { self != .green }

    /// 画的先后：问题段画在上面
    var drawOrder: Int {
        switch self {
        case .green: return 0
        case .gray: return 1
        case .yellow: return 2
        case .red: return 3
        }
    }
}

/// 一段已采路线（已经套好变换，地图坐标 cm）
struct SurveyRoute: Identifiable, Equatable {
    var id: String
    var session: String
    /// 这遍里第几段（从 1 开始）
    var index: Int
    var startMs: Int64
    var lengthM: Double
    var points: [Point2]
    var grade: RouteGrade
    var flat: Bool
    var likelyWrong: Bool?
    var residualUT: Double?
    var overlapM: Double?
    var driftM: Double?

    var start: Date { Date(timeIntervalSince1970: Double(startMs) / 1000) }

    /// 每段一个 id → 变换后的点。变换作用在原始位置上：p' = R(rot) (p - pivot) + pivot + d（同后台 routes.html fromEdit）
    static func build(from file: SurveyRouteFile) -> [SurveyRoute] {
        var count: [String: Int] = [:]
        var out: [SurveyRoute] = []
        for g in file.segments.sorted(by: { ($0.session, $0.t0Ms) < ($1.session, $1.t0Ms) }) {
            count[g.session, default: 0] += 1
            // 删掉的段不参与建图，不画
            if g.deleted == true { continue }
            let t = g.current
            let a = (t?.rotDeg ?? 0) * .pi / 180, c = cos(a), s = sin(a)
            let px = t?.pivotX ?? 0, py = t?.pivotY ?? 0
            let bx = px - (c * px - s * py) + (t?.dx ?? 0)
            let by = py - (s * px + c * py) + (t?.dy ?? 0)
            let pts = g.raw.compactMap { r -> Point2? in
                guard r.count >= 2, r[0].isFinite, r[1].isFinite else { return nil }
                return Point2(c * r[0] - s * r[1] + bx, s * r[0] + c * r[1] + by)
            }
            guard pts.count >= 2 else { continue }
            out.append(SurveyRoute(id: g.id, session: g.session, index: count[g.session] ?? 1, startMs: g.t0Ms,
                                   lengthM: g.lengthM, points: pts,
                                   grade: RouteGrade(rawValue: g.verdict.grade) ?? .gray,
                                   flat: g.verdict.flat == true, likelyWrong: g.verdict.likelyWrong,
                                   residualUT: g.verdict.residualUT, overlapM: g.verdict.overlapM, driftM: g.driftM))
        }
        return out
    }

    /// 点到这段折线的最近距离（cm）
    func distance(to p: Point2) -> Double {
        var best = Double.greatestFiniteMagnitude
        for i in 1..<points.count {
            let a = points[i - 1], b = points[i]
            let dx = b.x - a.x, dy = b.y - a.y, l2 = dx * dx + dy * dy
            let u = l2 > 0 ? min(max(((p.x - a.x) * dx + (p.y - a.y) * dy) / l2, 0), 1) : 0
            best = min(best, p.distance(to: Point2(a.x + u * dx, a.y + u * dy)))
        }
        return best
    }
}

/// 画在 MapCanvas 上的一段
struct SurveyRouteStroke: Identifiable {
    var id: String
    var points: [Point2]
    var color: Color
    /// 被筛掉、只当背景淡淡显示
    var faint: Bool
    var selected: Bool
    /// 画「!」：和别的路线对不上，而且更可能是这段漂偏了
    var warning: Bool
}

// MARK: - 筛选

/// 筛选条件（存在 UserDefaults 里，路线页和采集中的地图共用）
enum SurveyRouteFilter {
    static let problemsOnlyKey = "surveyRoutes.problemsOnly"
    static let timeKey = "surveyRoutes.time"
    static let showOthersKey = "surveyRoutes.showOthers"
    static let liveOverlayKey = "surveyRoutes.liveOverlay"

    /// 时间范围：all = 全部，today = 今天采的，recent3 = 最近 3 遍，s:<会话名> = 只看这一遍
    struct TimeOption: Hashable { var key: String; var title: String }
    static let timeOptions = [TimeOption(key: "all", title: "全部时间"), TimeOption(key: "today", title: "今天"),
                              TimeOption(key: "recent3", title: "最近 3 遍")]

    struct SessionInfo: Hashable { var name: String; var start: Date; var count: Int }

    static func timeTitle(_ key: String, routes: [SurveyRoute]) -> String {
        if let o = timeOptions.first(where: { $0.key == key }) { return o.title }
        if key.hasPrefix("s:") {
            let name = String(key.dropFirst(2))
            if let r = routes.first(where: { $0.session == name }) { return sessionTitle(r.start) }
            return "这一遍"
        }
        return "全部时间"
    }

    /// 各遍（按开始时间，新的在前）
    static func sessions(_ routes: [SurveyRoute]) -> [SessionInfo] {
        var first: [String: Int64] = [:], n: [String: Int] = [:]
        for r in routes {
            first[r.session] = min(first[r.session] ?? .max, r.startMs)
            n[r.session, default: 0] += 1
        }
        return first.sorted { $0.value > $1.value }
            .map { SessionInfo(name: $0.key, start: Date(timeIntervalSince1970: Double($0.value) / 1000), count: n[$0.key] ?? 0) }
    }

    static func timeMatches(_ routes: [SurveyRoute], key: String, now: Date = Date()) -> Set<String> {
        switch key {
        case "today":
            let cal = Calendar.current
            return Set(routes.filter { cal.isDate($0.start, inSameDayAs: now) }.map(\.id))
        case "recent3":
            let keep = Set(sessions(routes).prefix(3).map(\.name))
            return Set(routes.filter { keep.contains($0.session) }.map(\.id))
        default:
            if key.hasPrefix("s:") {
                let name = String(key.dropFirst(2))
                return Set(routes.filter { $0.session == name }.map(\.id))
            }
            return Set(routes.map(\.id))
        }
    }

    /// 选中的（按颜色 + 时间）
    static func visible(_ routes: [SurveyRoute], problemsOnly: Bool, time: String) -> [SurveyRoute] {
        let inTime = timeMatches(routes, key: time)
        return routes.filter { inTime.contains($0.id) && (!problemsOnly || $0.grade.isProblem) }
    }

    /// 要画的：选中的正常画（问题段在上面），筛掉的按 showOthers 淡淡画在底下当参照
    static func strokes(_ routes: [SurveyRoute], problemsOnly: Bool, time: String, showOthers: Bool,
                        selected: String? = nil) -> [SurveyRouteStroke] {
        let shown = Set(visible(routes, problemsOnly: problemsOnly, time: time).map(\.id))
        var out: [SurveyRouteStroke] = []
        if showOthers {
            for r in routes where !shown.contains(r.id) {
                out.append(SurveyRouteStroke(id: r.id, points: r.points, color: r.grade.color, faint: true,
                                             selected: false, warning: false))
            }
        }
        for r in routes.filter({ shown.contains($0.id) }).sorted(by: { $0.grade.drawOrder < $1.grade.drawOrder }) {
            out.append(SurveyRouteStroke(id: r.id, points: r.points, color: r.grade.color, faint: false,
                                         selected: r.id == selected,
                                         warning: r.likelyWrong == true && (r.grade == .yellow || r.grade == .red)))
        }
        return out
    }

    static func sessionTitle(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: d)
    }
}

// MARK: - 读取

@MainActor
final class SurveyRoutesStore: ObservableObject {
    static let shared = SurveyRoutesStore()

    @Published private(set) var mapId: String?
    @Published private(set) var routes: [SurveyRoute] = []
    /// 分段数据是云端什么时候生成的
    @Published private(set) var builtAt: Date?
    @Published private(set) var loading = false
    /// 没数据 / 出错时给人看的话
    @Published private(set) var message: String?
    private var loadedAt: Date?

    /// 读当前地图的路线分段。1 分钟内读过同一张图就不重复读（force 除外）
    func refresh(mapId: String?, force: Bool = false) async {
        guard let id = mapId else {
            routes = []; builtAt = nil; self.mapId = nil
            message = "还没有在用的地图"
            return
        }
        if !force, id == self.mapId, let t = loadedAt, Date().timeIntervalSince(t) < 60 { return }
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if id != self.mapId { routes = []; builtAt = nil }
        do {
            let d = try await Telemetry.shared.getData("api/segments/\(id)")
            let f = try JSONDecoder().decode(SurveyRouteFile.self, from: d)
            routes = SurveyRoute.build(from: f)
            builtAt = f.builtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            message = routes.isEmpty ? "云端还没有这张地图的已采路线" : nil
            AppLog.i("建图", "已采路线：\(routes.count) 段")
        } catch Telemetry.CloudError.http(404, _) {
            routes = []; builtAt = nil
            message = "这张地图还没有路线数据：采集上传后，云端重建一次地图（约 3～5 分钟）就有"
        } catch let e as Telemetry.CloudError {
            message = e.description
        } catch {
            message = "读已采路线失败：\(error.localizedDescription)"
        }
        self.mapId = id
        loadedAt = Date()
    }

    func counts(_ routes: [SurveyRoute]? = nil) -> [RouteGrade: Int] {
        var c: [RouteGrade: Int] = [:]
        for r in routes ?? self.routes { c[r.grade, default: 0] += 1 }
        return c
    }

    var warningCount: Int {
        routes.filter { $0.likelyWrong == true && ($0.grade == .yellow || $0.grade == .red) }.count
    }
}

// MARK: - 页面

/// 「建图 → 已采路线」：地图 + 按磁场一致性着色的已采路线，可按颜色和时间筛选，点一段看说明。只读。
@MainActor
struct SurveyRoutesView: View {
    @ObservedObject private var store = SurveyRoutesStore.shared
    @ObservedObject private var lib = MapLibrary.shared
    @ObservedObject private var storeData = StoreDataStore.shared

    @AppStorage(SurveyRouteFilter.problemsOnlyKey) private var problemsOnly = true
    @AppStorage(SurveyRouteFilter.timeKey) private var time = "all"
    @AppStorage(SurveyRouteFilter.showOthersKey) private var showOthers = true
    @State private var selected: String?

    private var visible: [SurveyRoute] {
        SurveyRouteFilter.visible(store.routes, problemsOnly: problemsOnly, time: time)
    }

    var body: some View {
        VStack(spacing: 0) {
            filterBar
                .padding(.horizontal, DS.Spacing.l)
                .padding(.vertical, DS.Spacing.s)
            ZStack {
                MapCanvas(map: AppEngines.shared.canvasMap,
                          fingerprints: [],
                          showFingerprints: false,
                          onTap: { select(at: $0) },
                          surveyRoutes: SurveyRouteFilter.strokes(store.routes, problemsOnly: problemsOnly, time: time,
                                                                  showOthers: showOthers, selected: selected),
                          productStyle: true,
                          accessibilitySummary: accessibilitySummary)
                if store.loading && store.routes.isEmpty {
                    LoadingStateView(title: "读取已采路线…")
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DS.Radius.card))
                } else if let m = store.message, store.routes.isEmpty {
                    EmptyStateView(systemImage: "point.topleft.down.curvedto.point.bottomright.up",
                                   title: "还没有已采路线", message: m,
                                   actionTitle: "重新读取", action: { Task { await store.refresh(mapId: lib.activeId, force: true) } })
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DS.Radius.card))
                        .padding(DS.Spacing.l)
                } else if visible.isEmpty && !store.routes.isEmpty {
                    StatusPill(text: problemsOnly ? "这个时间范围里没有问题段" : "这个时间范围里没有路线",
                               systemImage: "line.3.horizontal.decrease.circle", tone: .info)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(DS.Spacing.m)
                }
            }
            .frame(maxHeight: .infinity)
            bottomPanel
                .padding(DS.Spacing.l)
                .background(DS.Palette.surface.ignoresSafeArea(edges: .bottom))
        }
        .background(DS.Palette.background.ignoresSafeArea())
        .navigationTitle("已采路线")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Haptics.tap()
                    Task { await store.refresh(mapId: lib.activeId, force: true) }
                } label: {
                    if store.loading { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                }
                .accessibilityLabel("重新读取")
                .disabled(store.loading)
            }
        }
        .task { await store.refresh(mapId: lib.activeId) }
        .onChange(of: lib.activeId) { id in
            selected = nil
            Task { await store.refresh(mapId: id, force: true) }
        }
        .onChange(of: problemsOnly) { _ in dropHiddenSelection() }
        .onChange(of: time) { _ in dropHiddenSelection() }
        .onAppear { AppLog.tap("已采路线", "打开") }
    }

    // MARK: 筛选条

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.s) {
            HStack(spacing: DS.Spacing.s) {
                Picker("颜色", selection: $problemsOnly) {
                    Text("全部颜色").tag(false)
                    Text("只看问题").tag(true)
                }
                .pickerStyle(.segmented)
                .onChange(of: problemsOnly) { v in AppLog.tap("已采路线筛选", v ? "只看问题" : "全部颜色") }
                timeMenu
            }
            countRow
        }
    }

    private var timeMenu: some View {
        Menu {
            Picker("时间", selection: $time) {
                ForEach(SurveyRouteFilter.timeOptions, id: \.key) { Text($0.title).tag($0.key) }
            }
            let sessions = SurveyRouteFilter.sessions(store.routes)
            if !sessions.isEmpty {
                Section("只看某一遍") {
                    Picker("某一遍", selection: $time) {
                        ForEach(sessions, id: \.name) { s in
                            Text("\(SurveyRouteFilter.sessionTitle(s.start)) · \(s.count) 段").tag("s:" + s.name)
                        }
                    }
                }
            }
            Toggle("筛掉的路线淡淡显示", isOn: $showOthers)
        } label: {
            Label(SurveyRouteFilter.timeTitle(time, routes: store.routes), systemImage: "calendar")
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(DS.Palette.surface, in: Capsule())
        }
        .onChange(of: time) { v in AppLog.tap("已采路线筛选", SurveyRouteFilter.timeTitle(v, routes: store.routes)) }
    }

    /// 选中范围里各颜色多少段（筛掉颜色的也数，看得出总体）
    private var countRow: some View {
        let inTime = SurveyRouteFilter.visible(store.routes, problemsOnly: false, time: time)
        let c = store.counts(inTime)
        let warn = inTime.filter { $0.likelyWrong == true && ($0.grade == .yellow || $0.grade == .red) }.count
        return HStack(spacing: DS.Spacing.m) {
            ForEach(RouteGrade.allCases) { g in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(g.color).frame(width: 12, height: 4)
                    Text("\(g.short) \(c[g] ?? 0)").monospacedDigit()
                }
                .opacity(problemsOnly && !g.isProblem ? 0.45 : 1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(g.title) \(c[g] ?? 0) 段")
            }
            if warn > 0 {
                Label("\(warn)", systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(RouteGrade.yellow.color)
                    .accessibilityLabel("\(warn) 段更可能漂偏")
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(DS.Palette.textSecondary)
    }

    // MARK: 底部说明

    @ViewBuilder private var bottomPanel: some View {
        if let id = selected, let r = store.routes.first(where: { $0.id == id }) {
            detail(r)
        } else {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                Text("同一处走两遍，磁场读数应该一样。绿 = 和别的路线对得上；灰 = 只走过一遍，没法验证；黄 / 红 = 对不上，至少有一条画偏了。点一段看怎么补。")
                    .font(.footnote)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let b = store.builtAt {
                    Text("云端 \(SurveyRouteFilter.sessionTitle(b)) 生成。刚采的路线要等上传、云端重建地图后才出现；要挪 / 删路线去后台「建图路线」页。")
                        .font(.caption)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func detail(_ r: SurveyRoute) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.s) {
            HStack(spacing: DS.Spacing.s) {
                Circle().fill(r.grade.color).frame(width: 12, height: 12)
                Text(r.flat ? "灰 · 对得上，但这里磁场太平，验证不了" : "\(r.grade.short) · \(r.grade.title)")
                    .font(DS.Typography.headline)
                Spacer(minLength: 0)
                Button {
                    selected = nil
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(DS.Palette.textTertiary)
                }
                .accessibilityLabel("取消选中")
            }
            Text(facts(r))
                .font(.footnote)
                .foregroundStyle(DS.Palette.textSecondary)
            Text(advice(r))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func facts(_ r: SurveyRoute) -> String {
        var s = "\(SurveyRouteFilter.sessionTitle(r.start)) 那遍第 \(r.index) 段 · \(Fmt.f(r.lengthM, 1)) m"
        if let o = r.overlapM, o > 0 { s += " · 和别的路线重叠 \(Fmt.f(o, 1)) m" }
        if let x = r.residualUT { s += " · 残差 \(Fmt.f(x, 1)) µT" }
        return s
    }

    private func advice(_ r: SurveyRoute) -> String {
        switch r.grade {
        case .green:
            return "和别的路线对得上，不用补。"
        case .gray:
            if r.flat { return "重叠处磁场太平，再走一遍也很难验证，优先补别的灰段。" }
            return "只走过一遍，没法验证。下次采集从这段横穿，或沿它重叠走 3 m 以上。"
        case .yellow, .red:
            switch r.likelyWrong {
            case true?:
                let d = r.driftM.map { "（离起点 / 修正点已经走了 \(Int($0)) m）" } ?? ""
                return "! 更可能是这段漂偏了\(d)。去后台「建图路线」页挪正或删掉；在现场可以从附近墙角长按修正后重走这段。"
            case false?:
                return "和它对不上的那条离起点 / 修正点更远，更可能是那条偏了。"
            case nil:
                return "磁场分不出谁错：再走一条经过这里的路线来裁决，走前在附近墙角长按修正位置。"
            }
        }
    }

    // MARK: 动作

    /// 点地图：选中 1.5 m 内最近的一段（只在显示的里找），点空白处取消
    private func select(at p: Point2) {
        let best = visible.map { ($0.id, $0.distance(to: p)) }.min { $0.1 < $1.1 }
        if let b = best, b.1 <= 150 {
            selected = b.0
            Haptics.selection()
        } else {
            selected = nil
        }
    }

    private func dropHiddenSelection() {
        if let s = selected, !visible.contains(where: { $0.id == s }) { selected = nil }
    }

    private var accessibilitySummary: String {
        let c = store.counts(visible)
        return "已采路线 \(visible.count) 段：" + RouteGrade.allCases.map { "\($0.short) \(c[$0] ?? 0)" }.joined(separator: "，")
    }
}
