import SwiftUI

/// 功能开关。现在只做地磁定位，蓝牙相关的页面（蓝牙采集、蓝牙定位、指纹库 / 标签数据）先藏起来；
/// 代码都还在，改成 true 就回来（入口在「设置 → 开发者」）。
enum Features {
    static let bluetooth = false
}

/// 三种身份：
/// - 顾客（默认）：只有一屏地图导航，设置从地图右上角进入；只用云端（GitHub Actions）生成的正式地图；
/// - 员工（`staff`）：多出底部 Tab「建图 / 地图库」和设置里的员工工具（采集、诊断）。设置 → 关于里连点版本号 5 次解锁；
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

/// 员工模式的一级页面：导航 → 建图 → 地图库 → 设置。顾客模式只有导航一屏，见 docs/uiux-v2.md。
enum AppTab: String, Hashable {
    case navigate, mapping, library, settings

    var title: String {
        switch self {
        case .navigate: return "导航"
        case .mapping: return "建图"
        case .library: return "地图库"
        case .settings: return "设置"
        }
    }
}

struct ContentView: View {
    @State private var tab: AppTab = DemoMode.initialTab.flatMap(AppTab.init(rawValue:)) ?? .navigate
    @ObservedObject private var storeData = StoreDataStore.shared
    @ObservedObject private var store = MagMapStore.shared
    @ObservedObject private var magCal = MagCalibrationCenter.shared

    @ObservedObject private var mode = AppMode.shared
    @State private var showSettings = false

    /// 顾客：一屏地图，没有底部 Tab；员工：四个 Tab。
    @ViewBuilder private var root: some View {
        if mode.staff || (DemoMode.isOn && DemoMode.initialTab != nil) {
            TabView(selection: $tab) {
                NavigateView(tab: $tab)
                    .tabItem { Label(AppTab.navigate.title, systemImage: "location.north.circle.fill") }
                    .tag(AppTab.navigate)

                MappingView(tab: $tab)
                    .tabItem { Label(AppTab.mapping.title, systemImage: "figure.walk.motion") }
                    .tag(AppTab.mapping)

                LibraryView(tab: $tab)
                    .tabItem { Label(AppTab.library.title, systemImage: "map") }
                    .tag(AppTab.library)

                SettingsView(tab: $tab)
                    .tabItem { Label(AppTab.settings.title, systemImage: "gearshape") }
                    .tag(AppTab.settings)
            }
        } else {
            NavigateView(tab: $tab, onOpenSettings: { showSettings = true })
        }
    }

    var body: some View {
        root
        .sheet(isPresented: $showSettings) {
            SettingsView(tab: $tab, presentedAsSheet: true)
        }
        .onChange(of: mode.staff) { staff in
            if !staff { tab = .navigate }
        }
        .onChange(of: tab) { newValue in
            // 顾客模式没有其他页：跳到别的页（例如空状态里的按钮）就打开设置
            if !mode.staff && newValue != .navigate && !DemoMode.isOn {
                tab = .navigate
                showSettings = true
                return
            }
            Haptics.selection()
            AppLog.tap("切换页面", newValue.title)
        }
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
