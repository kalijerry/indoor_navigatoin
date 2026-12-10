import SwiftUI

/// 功能开关。现在只做地磁定位，蓝牙相关的页面（蓝牙采集、蓝牙定位、指纹库 / 标签数据）先藏起来；
/// 代码都还在，改成 true 就回来（入口在「设置 → 开发者」）。
enum Features {
    static let bluetooth = false
}

/// 三种身份：
/// - 顾客（默认）：一屏地图导航，设置从地图右上角进入；只用云端（GitHub Actions）生成的正式地图；
/// - 员工（`staff`）：设置里多出员工工具（建图、地图库、诊断）。设置 → 关于里连点版本号 5 次解锁；
/// - 开发者（`developer`，只在员工模式里能开）：全部功能——本机生成地图、导入数据、高级控制台、实验功能。
@MainActor
final class AppMode: ObservableObject {
    static let shared = AppMode()
    @Published var developer: Bool = UserDefaults.standard.bool(forKey: "developerMode") {
        didSet {
            UserDefaults.standard.set(developer, forKey: "developerMode")
            AppLog.i("应用", developer ? "切到开发者模式" : "切到普通模式")
            if !developer { MapLibrary.shared.ensureCloudActive() }
        }
    }
    /// 员工模式。第一次升级到这个版本时沿用开发者模式的开关，已经在用开发者模式的手机不受影响。
    @Published var staff: Bool = (UserDefaults.standard.object(forKey: "staffMode") as? Bool)
        ?? UserDefaults.standard.bool(forKey: "developerMode") {
        didSet {
            UserDefaults.standard.set(staff, forKey: "staffMode")
            AppLog.i("应用", staff ? "打开员工模式" : "回到顾客模式")
            if !staff && developer { developer = false }
        }
    }
}

/// App 里的几个页面。主界面只有导航一屏，其余从设置打开，见 docs/uiux-v2.md。
enum AppTab: String, Hashable, Identifiable {
    var id: String { rawValue }
    case navigate, mapping, library, settings, rewalk

    var title: String {
        switch self {
        case .navigate: return "导航"
        case .mapping: return "建图"
        case .library: return "地图库"
        case .settings: return "设置"
        case .rewalk: return "一键复走"
        }
    }
}

struct ContentView: View {
    @State private var tab: AppTab = .navigate
    @ObservedObject private var storeData = StoreDataStore.shared
    @ObservedObject private var store = MagMapStore.shared
    @ObservedObject private var magCal = MagCalibrationCenter.shared

    @ObservedObject private var mode = AppMode.shared
    @State private var showSettings = false

    /// 员工工具（建图 / 地图库）全屏打开
    @State private var tool: AppTab?

    /// 顾客和员工都是一屏地图；设置从右上角进，建图 / 地图库从设置里的「员工工具」全屏打开。
    /// `tab` 当路由用：别的页把它设成 .mapping / .library / .settings 就打开对应的页，打开后马上回到 .navigate。
    private var root: some View {
        NavigateView(tab: $tab, onOpenSettings: { showSettings = true })
    }

    private func route(_ t: AppTab) {
        guard t != .navigate else { return }
        tab = .navigate
        switch t {
        case .settings:
            if tool != nil {
                tool = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { showSettings = true }
            } else {
                showSettings = true
            }
        case .mapping, .library, .rewalk:
            if t == .rewalk && !mode.developer { return }
            guard mode.staff || DemoMode.isOn else { showSettings = true; return }
            if showSettings {
                // 先收起设置再弹全屏页，两个同时动 SwiftUI 会丢掉后一个
                showSettings = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { tool = t }
            } else {
                tool = t
            }
        case .navigate:
            break
        }
    }

    var body: some View {
        root
        .sheet(isPresented: $showSettings) {
            SettingsView(tab: $tab, presentedAsSheet: true)
        }
        .fullScreenCover(item: $tool) { t in
            switch t {
            case .mapping: MappingView(tab: $tab, onClose: { tool = nil })
            case .rewalk: RewalkView()
            default: LibraryView(tab: $tab, onClose: { tool = nil })
            }
        }
        .onChange(of: tab) { t in
            if t != .navigate { AppLog.tap("打开页面", t.title) }
            route(t)
        }
        .onAppear { if let t = DemoMode.initialTab.flatMap(AppTab.init(rawValue:)) { route(t) } }
        .onAppear {
            AppLog.i("应用", "启动")
            _ = MapLibrary.shared          // 第一次用：把现在的地图收进地图库
            AppEngines.shared.prepareIfNeeded()
        }
        // 换地图 / 地图内容更新：所有页面共用的引擎一起刷新
        .onChange(of: storeData.mapSignature) { _ in
            Telemetry.shared.mapChanged()
            AppEngines.shared.survey.coverage.invalidate()
            AppEngines.shared.refreshForMap()
        }
        // 通道变了（装上云端新版本）：重建覆盖网格
        .onChange(of: store.crosses.count) { _ in AppEngines.shared.configureCoverage() }
        // 启动时拉一次云端：普通模式自动装上云端正式地图，重装 App 后打开就有
        .task { if !DemoMode.isOn { await CloudMaps.shared.refresh() } }
        // 开始建图采集前的磁力计体检（约 2 秒）和强制校准页
        .overlay {
            if magCal.checking {
                ProgressView("检查磁力计…")
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .fullScreenCover(isPresented: $magCal.presented) { MagCalibrationView() }
    }
}
