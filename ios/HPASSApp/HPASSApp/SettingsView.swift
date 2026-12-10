import SwiftUI

/// 设置。
///
/// - 顾客模式：从地图右上角弹出，只有场地、定位、关于三组；
/// - 员工模式：一个 Tab，多出云端、诊断、员工 / 开发者工具。关于里连点版本号 5 次切到员工模式。
@MainActor
struct SettingsView: View {
    @Binding var tab: AppTab
    /// 顾客模式从地图弹出时为 true：右上角有「完成」
    var presentedAsSheet = false

    @Environment(\.dismiss) private var dismiss
    @State private var versionTaps = 0

    @ObservedObject private var mode = AppMode.shared
    @ObservedObject private var tel = Telemetry.shared
    @ObservedObject private var log = AppLog.shared

    @State private var showRoomScan = false
    @State private var showBLECollect = false
    @State private var showBLELive = false

    var body: some View {
        NavigationStack {
            Form {
                if mode.staff {
                    staffToolsSection
                    cloudSection
                    positioningSection
                    diagnosticsSection
                    developerSection
                } else {
                    venueSection
                    customerPositioningSection
                }
                aboutSection
            }
            .navigationTitle("设置")
            .toolbar {
                if presentedAsSheet {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }.fontWeight(.semibold)
                    }
                }
            }
        }
        .sheet(isPresented: $showRoomScan) { RoomScanView() }
        .sheet(isPresented: $showBLECollect) { CollectView() }
        .sheet(isPresented: $showBLELive) { LiveLocationView() }
    }

    // MARK: 顾客：场地

    @ObservedObject private var lib = MapLibrary.shared
    @ObservedObject private var cloud = CloudMaps.shared

    private var venueSection: some View {
        Section {
            HStack {
                DSRowLabel(title: "当前场地", systemImage: "map.fill", tint: DS.Palette.info)
                Spacer()
                MapPickerMenu(disabled: magnetic.phase != .idle)
                    .foregroundStyle(DS.Palette.textSecondary)
            }
            Button {
                Haptics.tap()
                Task { await cloud.refresh() }
            } label: {
                HStack {
                    DSRowLabel(title: "检查地图更新", systemImage: "arrow.triangle.2.circlepath", tint: DS.Palette.success)
                    Spacer()
                    if cloud.busy { ProgressView() }
                }
            }
            .foregroundStyle(DS.Palette.textPrimary)
            .disabled(cloud.busy || !tel.enabled)
            // 还没连云端（新装、口令没配）就拿不到地图：给一个入口
            if !tel.enabled {
                NavigationLink {
                    Form { TelemetrySection() }
                        .navigationTitle("连接云端")
                        .navigationBarTitleDisplayMode(.inline)
                } label: {
                    DSRowLabel(title: "连接云端", systemImage: "icloud", tint: DS.Palette.info, subtitle: "连上后自动下载场地地图")
                }
            }
        } header: {
            Text("场地")
        } footer: {
            if let m = cloud.message { Text(m) }
        }
    }

    // MARK: 顾客：定位

    private var customerPositioningSection: some View {
        Section {
            Toggle(isOn: $backgroundPositioning) {
                DSRowLabel(title: "锁屏后继续导航", systemImage: "lock.iphone", tint: DS.Palette.mapping)
            }
            Toggle(isOn: $magnetic.visualEnhancement) {
                DSRowLabel(title: "用摄像头提高精度", systemImage: "camera.fill", tint: DS.Palette.neutral)
            }
        } header: {
            Text("定位")
        } footer: {
            Text("定位只用手机的运动传感器和地磁，不需要摄像头。打开「用摄像头提高精度」后，手机竖着拿时才会开摄像头，更耗电。")
        }
    }

    // MARK: 员工工具

    private var staffToolsSection: some View {
        Section {
            Button { tab = .mapping } label: {
                DSRowLabel(title: "建图", systemImage: "figure.walk.motion", tint: DS.Palette.mapping, subtitle: "走一遍采集地磁，生成 / 更新地图")
            }
            .foregroundStyle(DS.Palette.textPrimary)
            Button { tab = .library } label: {
                DSRowLabel(title: "地图库", systemImage: "map", tint: DS.Palette.info, subtitle: "切换、下载、管理地图")
            }
            .foregroundStyle(DS.Palette.textPrimary)
        } header: {
            Text("员工工具")
        }
    }

    // MARK: 云端

    private var cloudSection: some View {
        Section {
            NavigationLink {
                Form { TelemetrySection() }
                    .navigationTitle("云端连接")
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                HStack {
                    DSRowLabel(title: "云端连接", systemImage: "icloud", tint: DS.Palette.info,
                               subtitle: tel.enabled ? tel.statusText : "未连接")
                    Spacer()
                    StatusPill(text: tel.status == .connected ? "已连接" : (tel.enabled ? "连接中" : "关闭"),
                               tone: tel.status == .connected ? .success : (tel.enabled ? .info : .neutral))
                }
            }
            Toggle(isOn: $tel.autoUpload) {
                DSRowLabel(title: "采集结束自动上传", systemImage: "arrow.up.circle", tint: DS.Palette.success)
            }
            .disabled(!tel.enabled)
        } header: {
            Text("云端")
        } footer: {
            Text("连上云端后，地图会自动下载和更新，采集记录会自动上传、由云端生成正式地图。")
        }
    }

    // MARK: 定位

    @ObservedObject private var magnetic = AppEngines.shared.magnetic
    @AppStorage("backgroundPositioning") private var backgroundPositioning = true
    @AppStorage("carryMotionEnabled") private var carryMotionEnabled = true

    private var positioningSection: some View {
        Section {
            Toggle(isOn: $backgroundPositioning) {
                DSRowLabel(title: "锁屏后继续定位", systemImage: "lock.iphone", tint: DS.Palette.success,
                           subtitle: "手机放口袋、按侧键锁屏也不中断")
            }
            Toggle(isOn: $carryMotionEnabled) {
                DSRowLabel(title: "按携带方式调整", systemImage: "figure.walk", tint: DS.Palette.info,
                           subtitle: "认出看屏 / 口袋 / 包里 / 打电话 / 甩手，分别处理（实验，下次开始定位生效）")
            }
            LoggedButton(name: "设置·校准磁力计") {
                MagCalibrationCenter.shared.calibrateManually()
            } label: {
                DSRowLabel(title: "校准磁力计", systemImage: "infinity", tint: DS.Palette.info,
                           subtitle: "拿手机画 8 字，算出手机自身的磁场；方向老是不对时做一次")
            }
            Toggle(isOn: $magnetic.visualEnhancement) {
                DSRowLabel(title: "视觉增强", systemImage: "camera.viewfinder", tint: DS.Palette.info,
                           subtitle: "可选：竖着拿时用摄像头认房间")
            }
        } header: {
            Text("定位")
        } footer: {
            Text("定位不需要摄像头，只靠运动传感器和地磁。拿在手里看屏最准；口袋、包里、打电话、甩手走时靠「按携带方式调整」，这些方式还在实测验证中。蓝牙标签只在 App 前台时扫描，锁屏后用不上。锁屏后继续定位要用到位置权限（只用最低精度保持 App 运行，不读取经纬度），状态栏会显示定位图标，会多耗一些电；不需要时可以关掉。视觉增强默认关，打开后只在手机竖着拿时开摄像头，认出房间时当一次位置参考，更耗电发热。")
        }
    }

    // MARK: 诊断

    private var diagnosticsSection: some View {
        Section("诊断") {
            NavigationLink {
                AccuracyTestView(survey: AppEngines.shared.survey, mapService: AppEngines.shared.mapService) {
                    startAccuracyTest()
                }
            } label: {
                DSRowLabel(title: "精度测试", systemImage: "scope", tint: .purple, subtitle: "走一圈测试路线，看定位准不准")
            }
            NavigationLink {
                PositionReviewView()
            } label: {
                DSRowLabel(title: "视觉复核", systemImage: "checkmark.seal", tint: .teal,
                           subtitle: "以视觉定位为真值，实时测地磁混合定位误差")
            }
            NavigationLink {
                OfficeCarryTestView { tab = .mapping }
            } label: {
                DSRowLabel(title: "双机测试", systemImage: "iphone.gen3.radiowaves.left.and.right", tint: .orange,
                           subtitle: "盲测机 + 伴随真值机，办公室携带方式测试")
            }
            NavigationLink {
                DataManagerView()
            } label: {
                DSRowLabel(title: "数据管理", systemImage: "externaldrive", tint: DS.Palette.neutral, subtitle: "采集记录、定位轨迹")
            }
            NavigationLink {
                LogView()
            } label: {
                DSRowLabel(title: "运行日志", systemImage: "list.bullet.rectangle", tint: DS.Palette.neutral,
                           subtitle: "\(log.entries.count) 条")
            }
        }
    }

    /// 精度测试：走一段不参与建图的测试路线，切到「建图」页显示进度
    private func startAccuracyTest() {
        let survey = AppEngines.shared.survey
        AppEngines.shared.accuracyTestRunning = true
        survey.isTestSession = true
        survey.evaluate = MagMapStore.shared.field != nil
        survey.start(note: "精度测试")
        if !survey.isRunning {
            AppEngines.shared.accuracyTestRunning = false
            survey.isTestSession = false
            Haptics.error()
        } else {
            tab = .mapping
        }
    }

    // MARK: 开发者

    @ViewBuilder private var developerSection: some View {
        Section {
            Toggle(isOn: $mode.staff) {
                DSRowLabel(title: "员工模式", systemImage: "person.badge.key", tint: DS.Palette.neutral,
                           subtitle: "关掉后回到顾客看到的界面")
            }
            Toggle(isOn: $mode.developer) {
                DSRowLabel(title: "开发者模式", systemImage: "hammer", tint: DS.Palette.warning)
            }
            // 房间扫描两种模式都能用（办公室分几次扫进同一张图）
            Button { showRoomScan = true } label: {
                DSRowLabel(title: "房间扫描", systemImage: "cube.transparent", tint: .teal, subtitle: "激光雷达扫描生成地图、接着扫、重扫精细化")
            }
            .foregroundStyle(DS.Palette.textPrimary)
            if mode.developer {
                Button { tab = .rewalk } label: {
                    DSRowLabel(title: "一键复走", systemImage: "repeat", tint: DS.Palette.mapping,
                               subtitle: "按路线分开录底图、跨时段证据和盲评")
                }
                .foregroundStyle(DS.Palette.textPrimary)
                NavigationLink {
                    MagneticView(onRewalk: { tab = .rewalk })
                } label: {
                    DSRowLabel(title: "高级控制台", systemImage: "slider.horizontal.below.square.and.square.filled",
                               tint: DS.Palette.mapping, subtitle: "点位、朝向、本机生成地图、3D / AR 校对、实验功能")
                }
                NavigationLink {
                    StoreDataView()
                } label: {
                    DSRowLabel(title: "场地数据与导入", systemImage: "square.and.arrow.down", tint: DS.Palette.info,
                               subtitle: "地图文件、服务器下载、蓝牙标签列表")
                }
                if Features.bluetooth {
                    Button { showBLECollect = true } label: {
                        DSRowLabel(title: "蓝牙信号采集", systemImage: "antenna.radiowaves.left.and.right", tint: DS.Palette.info)
                    }
                    .foregroundStyle(DS.Palette.textPrimary)
                    Button { showBLELive = true } label: {
                        DSRowLabel(title: "蓝牙定位", systemImage: "location.viewfinder", tint: DS.Palette.info)
                    }
                    .foregroundStyle(DS.Palette.textPrimary)
                }
            }
        } header: {
            Text("员工与开发者")
        } footer: {
            Text(mode.developer
                 ? "开发者模式：可以用本机生成的地图、导入数据、扫描房间和查看原始传感器数据。"
                 : "普通模式自动下载云端生成的正式地图，也能扫描、管理本机地图。打开开发者模式可以看到调试和实验功能。")
        }
    }

    // MARK: 关于

    private var aboutSection: some View {
        Section {
            HStack {
                Text("版本")
                Spacer()
                Text(AppVersion.display).foregroundStyle(DS.Palette.textSecondary)
            }
            .contentShape(Rectangle())
            .onTapGesture { versionTapped() }
            .accessibilityHint(mode.staff ? "" : "连点 5 次打开员工模式")
            if mode.staff {
                HStack {
                    Text("构建时间")
                    Spacer()
                    Text(AppVersion.buildDateText).foregroundStyle(DS.Palette.textSecondary)
                }
            }
            NavigationLink {
                ScrollView {
                    PermissionExplainer(items: PermissionExplainer.positioning).padding(DS.Spacing.l)
                }
                .navigationTitle("权限说明")
            } label: {
                DSRowLabel(title: "权限说明", systemImage: "hand.raised", tint: DS.Palette.success)
            }
        } header: { Text("关于") }
    }

    /// 连点版本号 5 次：切到员工模式（底部出现建图 / 地图库 Tab）
    private func versionTapped() {
        guard !mode.staff else { return }
        versionTaps += 1
        if versionTaps >= 5 {
            versionTaps = 0
            Haptics.success()
            mode.staff = true
            if presentedAsSheet { dismiss() }
        } else if versionTaps >= 3 {
            Haptics.tap()
        }
    }
}

/// App 版本信息：版本号 / 构建号由 CI（ios-adhoc.yml）按打包序号写入，构建时间和提交号写在 Info.plist 的自定义键里
enum AppVersion {
    private static func info(_ key: String) -> String {
        (Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "").trimmingCharacters(in: .whitespaces)
    }
    static var version: String { info("CFBundleShortVersionString") }
    static var build: String { info("CFBundleVersion") }
    static var commit: String { info("HPASSCommit") }

    /// 「0.1.57（57）」；构建号已含在版本号末尾时只显示版本号
    static var display: String {
        let v = version.isEmpty ? "-" : version
        if build.isEmpty || v.hasSuffix("." + build) { return v }
        return "\(v)（\(build)）"
    }

    /// CI 打包时写入的构建时间；本机 Xcode 编译时没有，就用可执行文件的修改时间
    static var buildDate: Date? {
        let s = info("HPASSBuildDate")
        if !s.isEmpty, let d = ISO8601DateFormatter().date(from: s) { return d }
        guard let path = Bundle.main.executablePath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return attrs[.modificationDate] as? Date
    }

    /// 「2026-11-12 19:58 · a1b2c3d」，本机编译的标「本机编译」
    static var buildDateText: String {
        var parts: [String] = []
        if let d = buildDate {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "yyyy-MM-dd HH:mm"
            parts.append(f.string(from: d))
        }
        parts.append(commit.isEmpty ? "本机编译" : commit)
        return parts.joined(separator: " · ")
    }
}
