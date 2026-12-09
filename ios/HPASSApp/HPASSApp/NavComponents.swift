import HPASSKit
import SwiftUI

// 导航页（第二版，见 docs/uiux-v2.md）用到的组件：目的地列表、底部抽屉、转向横幅、地点卡。
// 只读定位引擎的结果，不改定位。

// MARK: - 目的地

/// 地图里能去的地方：区域 / 房间物体，加上手动标的点。
struct NavPlace: Identifiable, Equatable {
    enum Kind { case area, point }
    let id: String
    let title: String
    let subtitle: String
    let kind: Kind
    let code: String?
    let position: Point2

    /// 按名字给一个图标和颜色（洗手间、出口、收银台这类常用地点更醒目）
    var style: (symbol: String, tint: Color) {
        let t = title
        if t.contains("洗手间") || t.contains("厕所") || t.contains("卫生间") || subtitle.contains("卫生间") { return ("toilet.fill", .indigo) }
        if t.contains("会议") || subtitle.contains("会议") { return ("person.3.fill", .purple) }
        if t.contains("厨房") || t.contains("餐") || subtitle.contains("厨房") || subtitle.contains("餐饮") { return ("fork.knife", .orange) }
        if t.contains("办公") || subtitle.contains("办公") { return ("desktopcomputer", .blue) }
        if t.contains("出口") || t.contains("入口") || t.contains("门") { return ("door.left.hand.open", .red) }
        if t.contains("收银") || t.contains("结账") { return ("cart.fill", .orange) }
        if t.contains("服务") || t.contains("咨询") { return ("info", .green) }
        if t.contains("电梯") || t.contains("楼梯") || t.contains("扶梯") { return ("figure.stairs", .teal) }
        if t.hasPrefix("房间") || subtitle == "房间" { return ("door.left.hand.closed", .cyan) }
        if kind == .point { return ("mappin", .pink) }
        return ("square.grid.2x2.fill", .blue)
    }

    /// 「快速前往」里放的常用地点
    var isEssential: Bool { kind == .area && !["square.grid.2x2.fill", "door.left.hand.closed", "desktopcomputer"].contains(style.symbol) }

    /// 能导航去的地方：地图里的房间 / 单元（有名字用名字，没有用类别 + 编号）、标注的区域。
    /// 房间扫描出来的家具（桌子、柜子…）不算地点，不列出来。员工模式另外列出手动标记点。
    static func all(map: StoreMap?, points: [MarkPoint], includeMarks: Bool) -> [NavPlace] {
        var out: [NavPlace] = []
        if let m = map {
            let skip: Set<String> = ["walkway", "structure", "column", "shaft", "opentobelow", "nonpublic", "unspecified"]
            var counts: [String: Int] = [:]
            for u in m.units where !skip.contains(u.category) && u.polygon.count >= 3 {
                let label = IMDFUnitCategory.label(u.category)
                let name = u.name?.trimmingCharacters(in: .whitespaces)
                let title: String
                if let name, !name.isEmpty {
                    title = name
                } else {
                    counts[label, default: 0] += 1
                    title = "\(label) \(counts[label]!)"
                }
                let n = Double(u.polygon.count)
                let c = Point2(u.polygon.map(\.x).reduce(0, +) / n, u.polygon.map(\.y).reduce(0, +) / n)
                out.append(NavPlace(id: "u-" + u.id, title: title, subtitle: label, kind: .area, code: nil, position: c))
            }
            for s in m.shelves where s.kind == .standard && !s.code.hasPrefix("Room-") {
                out.append(NavPlace(id: "s-" + s.code, title: "位置 \(s.code)", subtitle: "区域",
                                    kind: .area, code: s.code, position: Point2(s.x, s.y)))
            }
        }
        if includeMarks {
            for p in points {
                out.append(NavPlace(id: "p-" + p.id, title: "标记点 \(p.id)", subtitle: "手动标记的位置（员工）", kind: .point,
                                    code: nil, position: p.position))
            }
        }
        return out
    }
}

/// 步行时间 / 距离的文案（顾客看的，取整）
enum NavText {
    static let walkSpeed = 1.2  // m/s

    static func distance(_ cm: Double) -> String {
        let m = cm / 100
        if m < 1 { return "不到 1 米" }
        if m < 10 { return "\(Int(m.rounded())) 米" }
        return "\(Int((m / 5).rounded()) * 5) 米"
    }

    static func duration(_ cm: Double) -> String {
        let s = cm / 100 / walkSpeed
        return s < 60 ? "不到 1 分钟" : "\(Int((s / 60).rounded())) 分钟"
    }

    static func arrival(_ cm: Double) -> String {
        let d = Date().addingTimeInterval(cm / 100 / walkSpeed)
        let f = DateFormatter()
        f.dateFormat = "H:mm"
        return f.string(from: d)
    }
}

// MARK: - 底部抽屉

/// 浮在地图上的抽屉：三个高度，拖动把手切换；地图在抽屉外照常操作。
enum SheetDetent: CaseIterable { case peek, medium, large }

struct NavBottomSheet<Content: View>: View {
    @Binding var detent: SheetDetent
    var allowed: [SheetDetent] = SheetDetent.allCases
    @ViewBuilder var content: Content

    @GestureState private var drag: CGFloat = 0

    func height(_ d: SheetDetent, in h: CGFloat) -> CGFloat {
        switch d {
        case .peek: return 96
        case .medium: return min(400, h * 0.48)
        case .large: return h - 16
        }
    }

    var body: some View {
        GeometryReader { geo in
            let full = geo.size.height
            let target = height(detent, in: full)
            let h = max(84, min(full - 8, target - drag))
            VStack(spacing: 0) {
                Capsule().fill(Color(uiColor: .tertiaryLabel)).frame(width: 38, height: 5)
                    .frame(maxWidth: .infinity, minHeight: 22)
                    .contentShape(Rectangle())
                    .gesture(DragGesture()
                        .updating($drag) { v, s, _ in s = v.translation.height }
                        .onEnded { v in
                            let end = target - v.predictedEndTranslation.height
                            let best = allowed.min { abs(height($0, in: full) - end) < abs(height($1, in: full) - end) } ?? detent
                            if best != detent { Haptics.selection() }
                            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { detent = best }
                        })
                    .onTapGesture {
                        guard let i = allowed.firstIndex(of: detent) else { return }
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                            detent = allowed[(i + 1) % allowed.count]
                        }
                    }
                    .accessibilityElement()
                    .accessibilityLabel("调整面板高度")
                    .accessibilityAddTraits(.isButton)
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .frame(height: h)
            // 背景一直铺到屏幕底边（Home 条 / 底部 Tab 下面），内容留在安全区里
            .background(alignment: .top) {
                UnevenTopRounded(radius: 24)
                    .fill(.regularMaterial)
                    .shadow(color: .black.opacity(0.12), radius: 16, x: 0, y: -2)
                    .ignoresSafeArea(edges: .bottom)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }
}

/// 只有上面两个角是圆角（iOS 16 没有 UnevenRoundedRectangle）
struct UnevenTopRounded: Shape {
    var radius: CGFloat
    func path(in rect: CGRect) -> Path {
        Path(UIBezierPath(roundedRect: rect, byRoundingCorners: [.topLeft, .topRight],
                          cornerRadii: CGSize(width: radius, height: radius)).cgPath)
    }
}

// MARK: - 转向横幅

/// 导航时顶部的绿色横幅：大箭头、到下一个转弯的距离、怎么走、然后做什么。
struct NavBanner: View {
    enum Maneuver { case straight, left, right, uturn, arrive, offRoute, wait }
    let maneuver: Maneuver
    /// 「12 米」；没有就只显示 instruction
    var distance: String?
    let instruction: String
    var then: String?

    private var symbol: String {
        switch maneuver {
        case .straight: return "arrow.up"
        case .left: return "arrow.turn.up.left"
        case .right: return "arrow.turn.up.right"
        case .uturn: return "arrow.uturn.down"
        case .arrive: return "mappin.circle.fill"
        case .offRoute: return "arrow.triangle.2.circlepath"
        case .wait: return "location.magnifyingglass"
        }
    }

    private var tint: Color {
        switch maneuver {
        case .offRoute, .wait: return Color(red: 0.42, green: 0.42, blue: 0.45)
        default: return Color(red: 0.12, green: 0.48, blue: 0.28)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DS.Spacing.l) {
                Image(systemName: symbol)
                    .font(.system(size: 40, weight: .semibold))
                    .frame(width: 52)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    if let distance {
                        Text(distance)
                            .font(.system(.largeTitle, design: .rounded).weight(.bold))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                    }
                    Text(instruction)
                        .font(distance == nil ? .title2.weight(.bold) : .title3.weight(.semibold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
            }
            if let then {
                Divider().overlay(Color.white.opacity(0.3)).padding(.top, DS.Spacing.m)
                Text(then).font(.subheadline.weight(.medium)).opacity(0.9).padding(.top, DS.Spacing.s)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, DS.Spacing.l)
        .padding(.vertical, 14)
        .background(tint, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 14, x: 0, y: 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

// MARK: - 抽屉里的小组件

/// 搜索框（点了抽屉拉到最高）
struct NavSearchField: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    var onCancel: () -> Void

    var body: some View {
        HStack(spacing: DS.Spacing.s) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(DS.Palette.textSecondary)
                TextField("搜索地点", text: $text)
                    .focused(focused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                if !text.isEmpty {
                    Button { text = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(DS.Palette.textTertiary)
                    }
                    .accessibilityLabel("清除")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if focused.wrappedValue {
                Button("取消", action: onCancel).transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: focused.wrappedValue)
    }
}

/// 一行目的地
struct NavPlaceRow: View {
    let place: NavPlace
    var detail: String?

    var body: some View {
        HStack(spacing: DS.Spacing.m) {
            Image(systemName: place.style.symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(place.style.tint, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(place.title).foregroundStyle(DS.Palette.textPrimary)
                Text(place.subtitle).font(.footnote).foregroundStyle(DS.Palette.textSecondary)
            }
            Spacer(minLength: 0)
            if let detail {
                Text(detail).font(.subheadline).foregroundStyle(DS.Palette.textSecondary).monospacedDigit()
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// 「快速前往」的圆形大按钮
struct NavQuickButton: View {
    let place: NavPlace
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: place.style.symbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 54, height: 54)
                    .background(place.style.tint, in: Circle())
                Text(place.title).font(.caption).foregroundStyle(DS.Palette.textPrimary).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("去\(place.title)")
    }
}

/// 状态行：正在定位 / 信号弱
struct NavStatusRow: View {
    enum Tone { case locating, weak }
    let tone: Tone
    let title: String
    let message: String

    var body: some View {
        HStack(spacing: DS.Spacing.m) {
            if tone == .locating {
                ProgressView()
            } else {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(DS.Palette.warning)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(message).font(.footnote).foregroundStyle(DS.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(DS.Spacing.m)
        .background((tone == .locating ? DS.Palette.accent : DS.Palette.warning).opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// 地图右侧的一组方形浮动按钮（像系统地图那样连在一起）
struct NavControlGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .frame(width: 46)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 10, x: 0, y: 3)
    }
}

struct NavControlButton: View {
    let label: String
    var systemImage: String?
    var text: String?
    var active = false
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Group {
                if let text {
                    Text(text).font(.footnote.weight(.bold))
                } else if let systemImage {
                    Image(systemName: systemImage).font(.body.weight(.medium))
                }
            }
            .foregroundStyle(active ? Color.white : DS.Palette.accent)
            .frame(width: 46, height: 46)
            .background(active ? DS.Palette.accent : .clear)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
