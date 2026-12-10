import Combine
import HPASSKit
import SwiftUI

/// 导航页：全屏地图 + 底部抽屉（搜索 / 地点卡 / 剩余时间）+ 导航时顶部转向横幅。见 docs/uiux-v2.md。
///
/// 只用现有的定位引擎（`AppEngines.shared.magnetic`），不改算法。原始数值都在「设置 → 开发者 → 高级控制台」里。
@MainActor
struct NavigateView: View {
    @Binding var tab: AppTab
    /// 顾客模式没有底部 Tab，设置从右上角的按钮打开；员工模式为 nil（设置是一个 Tab）
    var onOpenSettings: (() -> Void)? = nil

    @ObservedObject private var engine = AppEngines.shared.magnetic
    @ObservedObject private var store = MagMapStore.shared
    @ObservedObject private var storeData = StoreDataStore.shared
    @ObservedObject private var lib = MapLibrary.shared
    @ObservedObject private var tel = Telemetry.shared

    @State private var follow = true
    @State private var detent: SheetDetent = .medium
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    /// 选中的目的地（预览路线 / 导航中）
    @State private var selected: NavPlace?
    /// 点了「开始」：顶部横幅 + 底部剩余时间
    @State private var navStarted = false
    @State private var startedAt: Date?
    /// 顾客第一次打开看过欢迎页没有
    @AppStorage("onboardingDone") private var onboardingDone = false
    @State private var showPermissions = false
    @State private var resetToken = 0
    /// 2D / 3D 视图（记住上次的选择）。3D 只是显示方式，定位完全一样。
    @AppStorage("navigate3D") private var show3D = false
    @StateObject private var model3D = Navigate3DModel()
    @State private var overviewToken = 0
    /// 轻提示（例如手机过热自动切回 2D）
    @State private var notice: String?
    /// AR 实景导航（全屏，摄像头只负责显示）
    @State private var showAR = false
    private var canShowAR: Bool { !demo && NavARController.isSupported && (phase == .tracking || phase == .navigating) }

    /// 底部卡片的几种状态
    enum Phase: Equatable { case noMap, idle, needFix, searching, needHeading, tracking, navigating, lost }

    // MARK: 演示数据（-uiDemo）

    private var demo: Bool { DemoMode.isOn }

    private var phase: Phase {
        if demo {
            switch DemoMode.state {
            case "idle": return .idle
            case "searching": return .searching
            case "tracking": return .tracking
            case "nomap": return .noMap
            default: return .navigating
            }
        }
        if !AppEngines.shared.hasVenueMap && store.field == nil { return .noMap }
        guard engine.phase == .live else { return .idle }
        switch engine.locState {
        case .searching: return .searching
        case .lost: return .lost
        default: break
        }
        guard engine.position != nil else { return engine.searching ? .searching : .needFix }
        if !engine.isTracking || engine.headingEditing { return .needHeading }
        return engine.navLabel != nil ? .navigating : .tracking
    }

    private var mapForCanvas: StoreMap? { demo ? DemoMode.map : AppEngines.shared.canvasMap }
    private var shownPosition: Point2? {
        if demo { return [.tracking, .navigating].contains(phase) ? DemoMode.position : nil }
        return engine.phase == .live ? engine.position : nil
    }
    private var shownHeading: Double { demo ? DemoMode.headingRad : engine.headingRad }
    private var shownUncertainty: Double { demo ? 120 : (engine.isTracking && !engine.searching ? engine.uncertaintyCm : 0) }
    private var shownRoute: Route? {
        if demo { return phase == .navigating ? DemoMode.route : nil }
        return engine.navRoute
    }

    var body: some View {
        ZStack {
            if phase == .noMap {
                noMapState
            } else {
                mapLayer.ignoresSafeArea(edges: .top)
                overlays
            }
        }
        .background(DS.Palette.mapFloor.ignoresSafeArea())
        .sheet(isPresented: $showPermissions) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: DS.Spacing.l) {
                        Text("定位只在你的手机上进行，不需要额外硬件。为了找到你的位置，App 会用到：")
                            .font(.callout).foregroundStyle(DS.Palette.textSecondary)
                        PermissionExplainer(items: PermissionExplainer.positioning)
                    }
                    .padding(DS.Spacing.l)
                }
                .navigationTitle("为什么需要这些权限")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("好") { showPermissions = false } } }
            }
            .presentationDetents([.medium, .large])
        }
        .fullScreenCover(isPresented: $showAR) {
            NavigateARView(engine: engine, onClose: { reason in
                showAR = false
                if let reason { notice = reason }
            }) {
                turnCard
            }
        }
        .onChange(of: engine.navRoute == nil) { gone in if gone { showAR = false } }
        .onAppear { AppEngines.shared.prepareIfNeeded(); checkThermal() }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification).receive(on: RunLoop.main)) { _ in
            checkThermal()
        }
        .onChange(of: engine.locState) { s in
            switch s {
            case .tracking: Haptics.success()
            case .lost: Haptics.warning()
            default: break
            }
        }
        .onChange(of: engine.navArrived) { arrived in
            if arrived && navStarted {
                Haptics.success()
                withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { detent = .medium }
            }
        }
        // 导航被别处停掉（高级控制台、到达后引擎自己结束）：界面复位
        .onChange(of: engine.navLabel == nil) { gone in if gone && !demo && (selected != nil || navStarted) { resetNavUI() } }
        // 顾客第一次打开：欢迎页，点「继续」后才开始定位、弹权限框
        .fullScreenCover(isPresented: Binding(get: { customer && !demo && !onboardingDone }, set: { _ in })) {
            OnboardingView { onboardingDone = true }
        }
        .onChange(of: onboardingDone) { _ in autoStartPositioning() }
        // 顾客打开就开始定位（顾客都是冷启动，不用点「开始」）
        .onAppear { autoStartPositioning() }
        .onChange(of: phase == .noMap) { _ in autoStartPositioning() }
        .onChange(of: engine.position) { _ in reportTelemetry() }
    }

    // MARK: 地图

    @ViewBuilder private var mapLayer: some View {
        // 设朝向要在 2D 里点地图，这时临时显示 2D
        if show3D, demo || !engine.headingEditing, let map = mapForCanvas {
            Navigate3DView(scene: model3D.ensure(map: map), state: state3D)
        } else {
            mapLayer2D
        }
    }

    private var state3D: Navigate3DState {
        let route = shownRoute
        return Navigate3DState(
            position: shownPosition,
            headingRad: shownHeading,
            headingReliable: demo ? true : (engine.isTracking && !engine.headingUncertain),
            uncertaintyCm: shownUncertainty,
            stale: !demo && engine.locState == .lost,
            trail: demo ? (shownPosition == nil ? [] : DemoMode.trail) : (engine.phase == .live ? engine.trail : []),
            route: route?.nodes.map(\.point) ?? [],
            targets: route?.nodes.filter(\.isTarget).map(\.point) ?? [],
            follow: follow,
            overviewToken: overviewToken)
    }

    private func set3D(_ on: Bool) {
        guard on != show3D else { return }
        show3D = on
        AppLog.tap("导航·视图", on ? "3D" : "2D")
        if !on { model3D.release() }
    }

    /// 手机过热时自动回 2D（3D 渲染比 2D 费电）。用户可以再手动切回来。
    private func checkThermal() {
        let t = ProcessInfo.processInfo.thermalState
        guard show3D, t == .serious || t == .critical else { return }
        set3D(false)
        notice = "手机温度较高，已切回 2D 地图以省电"
        AppLog.w("3D", "过热（\(t.rawValue)），自动切回 2D")
    }

    private var mapLayer2D: some View {
        MapCanvas(map: mapForCanvas,
                  fingerprints: [],
                  trail: demo ? (shownPosition == nil ? [] : DemoMode.trail) : (engine.phase == .live ? engine.trail : []),
                  position: shownPosition,
                  headingRad: shownHeading,
                  uncertaintyCm: shownUncertainty,
                  route: shownRoute,
                  showFingerprints: false,
                  highlightShelf: nil,
                  // 后验航向不可信（多峰 / 散布大）时不画精确的朝向箭头（NAV-003）
                  showHeading: demo ? true : ((engine.isTracking && !engine.headingUncertain) || engine.headingEditing),
                  positionStale: !demo && engine.locState == .lost,
                  headingEditing: !demo && engine.headingEditing,
                  onLongPress: longPress,
                  onDoubleTap: engine.phase == .live && engine.position != nil ? { engine.toggleHeadingEdit() } : nil,
                  onHeadingPoint: engine.phase == .live ? { engine.pointHeading(toward: $0) } : nil,
                  productStyle: true,
                  follow: follow && shownPosition != nil,
                  followAnchor: CGPoint(x: 0.5, y: inNav ? 0.58 : 0.36),
                  onUserInteract: { follow = false },
                  smooth: true,
                  showsResetButton: false,
                  accessibilitySummary: a11ySummary,
                  resetToken: resetToken)
    }

    /// 长按：我在这里（手动定位 / 修正）
    private var longPress: ((Point2) -> Void)? {
        guard !demo, engine.phase == .live, !engine.headingEditing else { return nil }
        return { p in
            engine.setAnchor(p)
            Haptics.heavy()
        }
    }

    private var a11ySummary: String {
        if !demo, let hint = engine.calibrationHint { return hint }
        switch phase {
        case .tracking, .navigating:
            let m = shownUncertainty / 100
            return "已定位，精度约 \(Fmt.f(max(m, 0.5), 1)) 米，" + Self.directionText(shownHeading)
        case .searching: return "正在寻找你的位置"
        case .lost: return "定位信号弱，位置已暂停更新"
        default: return "未定位"
        }
    }

    /// 地图系朝向（0 = 地图下方，dx = sinθ）→ 朝地图哪边
    static func directionText(_ h: Double) -> String {
        let dx = sin(h), dy = cos(h)
        if abs(dx) > abs(dy) { return dx > 0 ? "面朝地图右侧" : "面朝地图左侧" }
        return dy > 0 ? "面朝地图下方" : "面朝地图上方"
    }

    // MARK: 浮层

    /// 顾客模式（员工模式的员工工具在设置里）
    @ObservedObject private var mode = AppMode.shared
    private var customer: Bool { !mode.staff }

    /// 正在跟着路线走（点了「开始」）；预览路线时为 false
    private var inNav: Bool {
        if demo { return phase == .navigating }
        return engine.navLabel != nil && navStarted && !engine.navArrived
    }
    private var arrived: Bool { !demo && engine.navLabel != nil && navStarted && engine.navArrived }
    private var previewing: Bool { !demo && engine.navLabel != nil && !navStarted }

    private var overlays: some View {
        ZStack(alignment: .top) {
            VStack(spacing: DS.Spacing.s) {
                if inNav {
                    navBanner.padding(.horizontal, DS.Spacing.s)
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    topBar.padding(.horizontal, DS.Spacing.m)
                        .opacity(detent == .large ? 0 : 1)
                        .transition(.opacity)
                }
                if let n = notice {
                    ErrorBanner(message: n, onDismiss: { notice = nil })
                        .padding(.horizontal, DS.Spacing.l)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let err = engine.lastError, !demo {
                    ErrorBanner(message: err, onDismiss: { engine.clearError() })
                        .padding(.horizontal, DS.Spacing.l)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if !demo, let hint = engine.calibrationHint {
                    Text(hint).font(.callout.weight(.semibold))
                        .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                HStack {
                    Spacer()
                    sideControls
                }
                .padding(.horizontal, DS.Spacing.m)
                .opacity(detent == .large ? 0 : 1)
                Spacer()
            }
            .padding(.top, DS.Spacing.xs)

            NavBottomSheet(detent: $detent, allowed: inNav ? [.peek] : (arrived ? [.medium] : SheetDetent.allCases)) {
                sheetContent
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.86), value: inNav)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: phase)
    }

    private var topBar: some View {
        HStack(spacing: DS.Spacing.s) {
            HStack(spacing: 6) {
                Circle().fill(venueDotColor).frame(width: 8, height: 8).accessibilityHidden(true)
                if demo {
                    Text("示例场地").font(.footnote.weight(.semibold))
                } else {
                    MapPickerMenu(disabled: engine.phase != .idle)
                        .foregroundStyle(DS.Palette.textPrimary)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 38)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.1), radius: 10, x: 0, y: 2)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("场地，\(venueStatusText)")
            Spacer(minLength: DS.Spacing.s)
            if mode.developer {
                Button("一键复走") { tab = .rewalk }
                    .font(DS.Typography.caption)
                    .buttonStyle(.bordered)
                    .background(.regularMaterial, in: Capsule())
            }
            if let onOpenSettings {
                Button {
                    Haptics.tap()
                    onOpenSettings()
                } label: {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 34))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .background(.regularMaterial, in: Circle())
                        .shadow(color: .black.opacity(0.1), radius: 10, x: 0, y: 2)
                        .frame(width: DS.minTap, height: DS.minTap)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("设置")
            }
        }
    }

    private var venueDotColor: Color {
        switch phase {
        case .tracking, .navigating: return DS.Palette.success
        case .lost: return DS.Palette.warning
        case .searching, .needFix, .needHeading: return DS.Palette.accent
        default: return DS.Palette.neutral
        }
    }

    private var venueStatusText: String {
        switch phase {
        case .tracking, .navigating: return "已定位"
        case .lost: return "定位信号弱"
        case .searching, .needFix: return "正在定位"
        case .needHeading: return "确认朝向"
        default: return "未定位"
        }
    }

    private var floors: [String] {
        let name = (demo ? DemoMode.map.floorName : storeData.map?.floorName) ?? "1F"
        return [name.count > 4 ? String(name.prefix(4)) : name]
    }

    private var sideControls: some View {
        VStack(spacing: DS.Spacing.s) {
            NavControlGroup {
                NavControlButton(label: show3D ? "切换到 2D 地图" : "切换到 3D 地图", text: show3D ? "3D" : "2D", active: show3D) {
                    set3D(!show3D)
                }
                .disabled(mapForCanvas == nil)
                if canShowAR {
                    Divider()
                    NavControlButton(label: "打开 AR 实景导航", systemImage: "arkit") {
                        AppLog.tap("导航·AR", "打开")
                        // 预览路线时点 AR 等于开始导航；没选目的地就直接打开 AR（AR 页会提示先搜目的地）
                        if previewing { startNavigation() }
                        showAR = true
                    }
                    .transition(.scale.combined(with: .opacity))
                }
            }
            NavControlGroup {
                if inNav {
                    NavControlButton(label: follow ? "查看全程" : "回到我的位置", systemImage: follow ? "map" : "location.fill") {
                        if follow { follow = false; resetToken += 1; overviewToken += 1 } else { follow = true }
                    }
                } else {
                    NavControlButton(label: follow ? "正在跟随我的位置" : "跟随我的位置",
                                     systemImage: follow && shownPosition != nil ? "location.fill" : "location") {
                        if shownPosition == nil { notice = "还在定位，拿着手机往前走几步"; return }
                        follow = true
                    }
                    Divider()
                    NavControlButton(label: "显示全图", systemImage: "map") {
                        follow = false
                        resetToken += 1
                        overviewToken += 1
                    }
                }
            }
        }
    }

    // MARK: 抽屉内容

    @ViewBuilder private var sheetContent: some View {
        if arrived {
            arrivedCard
        } else if inNav {
            navBar
        } else if previewing, let place = selected {
            placeCard(place)
        } else {
            switch phase {
            case .noMap:
                EmptyView()
            case .idle:
                startCard
            case .needHeading:
                headingCard
            default:
                homeContent
            }
        }
    }

    /// 员工模式：手动开始定位（顾客模式打开就自动开始）
    private var startCard: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.m) {
            Text("开始室内定位").font(DS.Typography.title)
            Text("只用运动传感器和地磁，不需要摄像头。").font(.callout).foregroundStyle(DS.Palette.textSecondary)
            Button { startPositioning() } label: { Label("开始定位", systemImage: "location.fill") }
                .buttonStyle(.dsPrimary)
            HStack {
                Button("为什么需要这些权限？") { showPermissions = true }
                Spacer()
                // 只有连着云端后台（测试机）才有：上次实测上传后，直接在手机上看分析报告
                if tel.enabled, let s = tel.lastLiveSession, let u = tel.reportURL(session: s) {
                    Link("上次实测报告", destination: u)
                }
            }
            .font(.footnote.weight(.medium))
        }
        .padding(.horizontal, DS.Spacing.l)
    }

    private var headingCard: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.m) {
            Text(engine.headingEditing ? "在地图上点一下你面朝的方向" : "确认你面朝的方向").font(DS.Typography.title)
            Text("箭头指向你正前方后点「确定」。").font(.callout).foregroundStyle(DS.Palette.textSecondary)
            Button(engine.headingEditing ? "确定" : "设置朝向") {
                Haptics.tap()
                engine.toggleHeadingEdit()
            }
            .buttonStyle(.dsPrimary)
            Button("停止定位", role: .destructive) { stopPositioning() }
                .buttonStyle(.dsSecondaryTint(DS.Palette.danger))
        }
        .padding(.horizontal, DS.Spacing.l)
    }

    // 首页：搜索 + 状态 + 快速前往 + 全部地点

    private var places: [NavPlace] { NavPlace.all(map: storeData.map, points: store.points, includeMarks: !customer) }

    private var filteredPlaces: [NavPlace] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return Array(places.prefix(80)) }
        return Array(places.filter { $0.title.localizedCaseInsensitiveContains(q) || ($0.code?.localizedCaseInsensitiveContains(q) ?? false) }.prefix(80))
    }

    private var homeContent: some View {
        VStack(spacing: DS.Spacing.m) {
            NavSearchField(text: $query, focused: $searchFocused) {
                query = ""
                searchFocused = false
                withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { detent = .medium }
            }
            .padding(.horizontal, DS.Spacing.l)
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Spacing.m) {
                    if !searchFocused && query.isEmpty {
                        statusRow
                        let quick = places.filter(\.isEssential).prefix(4)
                        if !quick.isEmpty {
                            sectionTitle("快速前往")
                            HStack(alignment: .top, spacing: DS.Spacing.s) {
                                ForEach(Array(quick)) { p in NavQuickButton(place: p) { choose(p) } }
                            }
                        }
                    }
                    if places.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "mappin.slash").font(.title2).foregroundStyle(DS.Palette.textTertiary)
                            Text("这个场地还没有可以搜索的地点").font(.callout.weight(.medium))
                            Text(customer ? "场地标注好房间和设施后，会显示在这里。" : "在地图库或高级控制台给房间起名字、设类别后会显示在这里。")
                                .font(.footnote).foregroundStyle(DS.Palette.textSecondary).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, DS.Spacing.xl)
                    } else if filteredPlaces.isEmpty {
                        Text("没有找到「\(query)」").font(.callout).foregroundStyle(DS.Palette.textSecondary)
                            .frame(maxWidth: .infinity).padding(.vertical, DS.Spacing.xl)
                    } else {
                        sectionTitle(query.isEmpty ? "全部地点" : "结果")
                        LazyVStack(spacing: 0) {
                            ForEach(filteredPlaces) { p in
                                Button { choose(p) } label: {
                                    NavPlaceRow(place: p, detail: distanceText(p))
                                        .padding(.horizontal, DS.Spacing.m)
                                }
                                .buttonStyle(.plain)
                                if p.id != filteredPlaces.last?.id { Divider().padding(.leading, 60) }
                            }
                        }
                        .padding(.vertical, 4)
                        .background(DS.Palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
                .padding(.horizontal, DS.Spacing.l)
                .padding(.bottom, 40)
            }
            .scrollDismissesKeyboard(.immediately)
        }
        .onChange(of: searchFocused) { f in
            if f { withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { detent = .large } }
        }
    }

    @ViewBuilder private var statusRow: some View {
        switch phase {
        case .searching, .needFix:
            NavStatusRow(tone: .locating, title: "正在确定你的位置", message: "拿着手机正常往前走，几步后就好")
        case .lost:
            NavStatusRow(tone: .weak, title: "定位信号弱", message: "走回常走的通道会自动恢复")
        default:
            EmptyView()
        }
    }

    private func sectionTitle(_ t: String) -> some View {
        Text(t).font(.footnote.weight(.semibold)).foregroundStyle(DS.Palette.textSecondary)
            .padding(.leading, 4).padding(.top, 4)
    }

    private func distanceText(_ p: NavPlace) -> String? {
        guard let here = engine.position, engine.phase == .live else { return nil }
        return NavText.distance(here.distance(to: p.position) * 1.2)
    }

    // 地点卡：名称、开始 / 实景、距离 / 步行 / 到达、路线步骤

    private func placeCard(_ p: NavPlace) -> some View {
        let total = engine.navHint?.remainingDistance ?? engine.navRoute?.length ?? 0
        return ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.l) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(p.title).font(.title.weight(.bold))
                        Text("\(p.subtitle) · \(floors.first ?? "1F")").font(.subheadline).foregroundStyle(DS.Palette.textSecondary)
                    }
                    Spacer()
                    Button { closePreview() } label: {
                        Image(systemName: "xmark").font(.footnote.weight(.bold))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .frame(width: 30, height: 30)
                            .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }
                HStack(spacing: DS.Spacing.s) {
                    Button { startNavigation() } label: {
                        Label(engine.navRoute == nil ? "开始" : "开始 · \(NavText.duration(total))", systemImage: "figure.walk")
                    }
                    .buttonStyle(.dsPrimary)
                    .layoutPriority(1)
                    if NavARController.isSupported {
                        Button {
                            startNavigation()
                            showAR = true
                        } label: { Label("实景", systemImage: "arkit") }
                        .buttonStyle(.dsSecondary)
                        .frame(maxWidth: 130)
                    }
                }
                if engine.navRoute != nil {
                    HStack(spacing: 0) {
                        fact("距离", NavText.distance(total))
                        Divider().frame(height: 34)
                        fact("步行", NavText.duration(total)).padding(.leading, DS.Spacing.m)
                        Divider().frame(height: 34)
                        fact("到达", NavText.arrival(total)).padding(.leading, DS.Spacing.m)
                    }
                    .padding(.top, DS.Spacing.xs)
                    if let r = engine.navRoute, !routeSteps(r, place: p).isEmpty {
                        sectionTitle("路线")
                        VStack(alignment: .leading, spacing: 0) {
                            let steps = routeSteps(r, place: p)
                            ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                                HStack(alignment: .top, spacing: DS.Spacing.m) {
                                    VStack(spacing: 0) {
                                        Image(systemName: s.symbol)
                                            .font(.footnote.weight(.bold)).foregroundStyle(.white)
                                            .frame(width: 30, height: 30)
                                            .background(i == steps.count - 1 ? p.style.tint : DS.Palette.accent, in: Circle())
                                        if i < steps.count - 1 {
                                            Capsule().fill(DS.Palette.accent.opacity(0.35)).frame(width: 3).frame(minHeight: 18)
                                        }
                                    }
                                    Text(s.text).font(.body.weight(.medium)).padding(.top, 5)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                } else {
                    HStack(spacing: DS.Spacing.s) {
                        ProgressView()
                        Text("正在规划路线…").foregroundStyle(DS.Palette.textSecondary)
                    }
                }
            }
            .padding(.horizontal, DS.Spacing.l)
            .padding(.bottom, 40)
        }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(DS.Palette.textSecondary)
            Text(value).font(.headline).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private struct Step { let symbol: String; let text: String }

    private func routeSteps(_ r: Route, place: NavPlace) -> [Step] {
        var out: [Step] = []
        var last = 0.0
        for t in r.turns where t.direction != .straight {
            let seg = NavText.distance(max(0, t.chainage - last))
            switch t.direction {
            case .left: out.append(Step(symbol: "arrow.turn.up.left", text: "\(out.isEmpty ? "直行" : "再走") \(seg)，左转"))
            case .right: out.append(Step(symbol: "arrow.turn.up.right", text: "\(out.isEmpty ? "直行" : "再走") \(seg)，右转"))
            case .uturn: out.append(Step(symbol: "arrow.uturn.down", text: "\(out.isEmpty ? "直行" : "再走") \(seg)，掉头"))
            case .straight: break
            }
            last = t.chainage
        }
        out.append(Step(symbol: place.style.symbol, text: "\(out.isEmpty ? "直行" : "再走") \(NavText.distance(max(0, r.length - last)))，到达\(place.title)"))
        return out
    }

    // 导航中：剩余时间 / 距离 / 结束

    private var navBar: some View {
        let rem = demo ? 2700 : (engine.navHint?.remainingDistance ?? engine.navRoute?.length ?? 0)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(NavText.duration(rem))
                    .font(.system(.title, design: .rounded).weight(.bold))
                    .foregroundStyle(DS.Palette.success)
                Text("\(NavText.distance(rem)) · \(NavText.arrival(rem)) 到达")
                    .font(.subheadline).foregroundStyle(DS.Palette.textSecondary).monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Button {
                endNavigation()
            } label: {
                Text("结束").font(.headline).foregroundStyle(.white)
                    .padding(.horizontal, 24).frame(height: 46)
                    .background(DS.Palette.danger, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("结束导航")
        }
        .padding(.horizontal, DS.Spacing.l)
    }

    private var arrivedCard: some View {
        VStack(spacing: DS.Spacing.s) {
            Image(systemName: "checkmark")
                .font(.system(size: 30, weight: .bold)).foregroundStyle(.white)
                .frame(width: 64, height: 64)
                .background(DS.Palette.success, in: Circle())
                .padding(.top, DS.Spacing.xs)
            Text("已到达\(engine.navLabel.map { selected?.title ?? $0 } ?? "")").font(.title2.weight(.bold))
            if let s = startedAt {
                Text("用时 \(Self.durationText(Date().timeIntervalSince(s)))")
                    .font(.subheadline).foregroundStyle(DS.Palette.textSecondary)
            }
            Button("完成") { endNavigation() }
                .buttonStyle(.dsPrimary)
                .padding(.top, DS.Spacing.m)
        }
        .padding(.horizontal, DS.Spacing.l)
        .accessibilityElement(children: .contain)
    }

    static func durationText(_ s: TimeInterval) -> String {
        let n = Int(s.rounded())
        return n < 60 ? "\(n) 秒" : "\(n / 60) 分 \(n % 60) 秒"
    }

    // 顶部转向横幅

    @ViewBuilder private var navBanner: some View {
        if demo {
            NavBanner(maneuver: .left, distance: "8 米", instruction: "左转", then: "然后到达 位置 A-12")
        } else {
            let b = bannerContent
            NavBanner(maneuver: b.0, distance: b.1, instruction: b.2, then: b.3)
        }
    }

    private var bannerContent: (NavBanner.Maneuver, String?, String, String?) {
        let name = selected?.title ?? engine.navLabel ?? "目的地"
        guard let h = engine.navHint else {
            return (.wait, nil, engine.position == nil ? "等待定位…" : "正在规划路线…", nil)
        }
        if h.isOffRoute { return (.offRoute, nil, "偏离路线，正在重新规划", nil) }
        if h.quality.pausesNavigation { return (.wait, nil, "正在确认位置…", nil) }
        if h.quality == .coarse { return (.straight, nil, "先朝目的地方向走", nil) }
        if h.remainingDistance <= NavInstruction.arriveCm { return (.arrive, nil, "快到了，\(name)就在附近", nil) }
        // 定位不够准时不出转向箭头（NAV-004）
        if h.quality.allowsTurnInstructions, let t = NavInstruction.nextTurn(h), t.direction != .straight, t.distanceCm <= 1500 {
            let m: NavBanner.Maneuver = t.direction == .left ? .left : (t.direction == .right ? .right : .uturn)
            let word = t.direction == .left ? "左转" : (t.direction == .right ? "右转" : "掉头")
            return (m, NavText.distance(t.distanceCm), word, thenText(after: h.alongDistance + t.distanceCm, h: h, name: name))
        }
        let d = h.distanceToNextTurn ?? h.remainingDistance
        return (.straight, NavText.distance(d), "沿路线直行", thenText(after: h.alongDistance + d - 1, h: h, name: name))
    }

    private func thenText(after chainage: Double, h: NavHint, name: String) -> String? {
        if let t = h.route.turns.first(where: { $0.chainage > chainage + 1 && $0.direction != .straight }) {
            switch t.direction {
            case .left: return "然后左转"
            case .right: return "然后右转"
            case .uturn: return "然后掉头"
            case .straight: return nil
            }
        }
        return "然后到达\(name)"
    }

    /// AR 页底部用的提示（和顶部横幅同一份内容）
    @ViewBuilder private var turnCard: some View {
        navBanner
    }

    // MARK: 导航动作

    private func choose(_ p: NavPlace) {
        guard demo || engine.position != nil, engine.phase == .live else {
            Haptics.warning()
            notice = "还在定位，拿着手机往前走几步就能规划路线"
            return
        }
        Haptics.tap()
        searchFocused = false
        query = ""
        selected = p
        navStarted = false
        if let code = p.code, p.kind == .area, !code.hasPrefix("Room-") {
            engine.navigateToShelf(code: code)
        } else {
            engine.navigate(to: p.position, label: p.title)
        }
        AppLog.tap("导航·目的地", p.title)
        follow = false
        resetToken += 1
        overviewToken += 1
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { detent = .medium }
    }

    private func startNavigation() {
        Haptics.success()
        navStarted = true
        startedAt = Date()
        follow = true
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { detent = .peek }
        AppLog.tap("导航·开始", selected?.title ?? engine.navLabel ?? "")
    }

    private func closePreview() {
        Haptics.tap()
        engine.stopNavigation()
        resetNavUI()
    }

    private func endNavigation() {
        Haptics.tap()
        engine.stopNavigation()
        resetNavUI()
    }

    private func resetNavUI() {
        selected = nil
        navStarted = false
        startedAt = nil
        showAR = false
        follow = true
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { detent = .medium }
    }

    // MARK: 空状态

    private var noMapState: some View {
        VStack {
            Spacer()
            if customer {
                // 顾客：地图由云端自动下发，这里只给「重试」
                EmptyStateView(systemImage: "map",
                               title: "这里还没有地图",
                               message: "连上网络后会自动下载这个场地的地图。",
                               actionTitle: "重试",
                               action: { Task { await CloudMaps.shared.refresh() } },
                               secondaryTitle: "设置",
                               secondaryAction: { onOpenSettings?() })
            } else {
                EmptyStateView(systemImage: "map",
                               title: "还没有可用的地图",
                               message: "先在地图库里下载场地地图，或者自己走一遍生成地图，然后就能在室内定位和导航了。",
                               actionTitle: "打开地图库",
                               action: { tab = .library },
                               secondaryTitle: "去建图",
                               secondaryAction: { tab = .mapping })
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: 动作

    private var canAutoLocate: Bool {
        (store.field != nil || engine.visualAvailable) && store.usesStoreMap
    }

    private func startPositioning() {
        guard !demo else { return }
        Haptics.tap()
        follow = true
        engine.startLive()
        // 有地图数据就直接开始自动找位置，用户只需要往前走
        if engine.phase == .live && canAutoLocate { engine.startColdSearch() }
    }

    private func autoStartPositioning() {
        // 顾客看过欢迎页才开始；员工模式直接开始
        guard !demo, onboardingDone || !customer, phase == .idle, engine.phase == .idle else { return }
        AppLog.i("导航", "打开即自动开始定位")
        startPositioning()
    }

    private func stopPositioning() {
        Haptics.tap()
        engine.stopNavigation()
        engine.stopLive()
    }

    private func reportTelemetry() {
        guard !demo, tab == .navigate else { return }
        let loc: String = {
            switch engine.locState {
            case .tracking: return "tracking"
            case .searching: return "searching"
            case .lost: return "lost"
            default: return "idle"
            }
        }()
        Telemetry.shared.state(mode: "live", position: engine.position, uncertaintyCm: engine.uncertaintyCm,
                               headingRad: engine.headingRad, loc: loc, ble: engine.bleTagsHeard,
                               extra: ["visualFixes": engine.visualFixes, "changedSpots": engine.changedSpots.count,
                                       "outside": engine.bleOutside])
    }
}
