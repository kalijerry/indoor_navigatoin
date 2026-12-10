import HPASSKit
import SwiftUI

@MainActor
struct RewalkView: View {
    @StateObject private var flow = RewalkCoordinator()
    @ObservedObject private var survey = AppEngines.shared.survey
    @ObservedObject private var magnetic = AppEngines.shared.magnetic
    @ObservedObject private var library = MapLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var addSegment = false
    @State private var route = ""
    @State private var segment = ""
    @State private var confirmSwitch = false
    @State private var anchorCount = 0

    var body: some View {
        NavigationStack {
            Group {
                if let run = flow.recording, let plan = flow.selected?.plan, let walk = plan.nextWalk {
                    VStack(alignment: .leading, spacing: DS.Spacing.s) {
                        Text("\(plan.route) · \(plan.segment) · \(walk.caption)")
                            .font(DS.Typography.headline).padding(.horizontal)
                        if walk.role == .blind {
                            blindRecording(run)
                        } else {
                            MappingView(tab: .constant(.mapping), recordingOnly: true)
                        }
                    }
                } else { planPage }
            }
            .navigationTitle("一键复走")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !flow.busy {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                }
            }
        }
        .interactiveDismissDisabled(flow.busy)
        .modifier(RewalkCalibrationSheet(center: flow.calibration))
        .sheet(isPresented: Binding(get: { flow.pending != nil && flow.recording == nil }, set: { _ in })) {
            RewalkNotes(flow: flow).interactiveDismissDisabled()
        }
        .alert("结束当前实时定位，开始复走检查？", isPresented: $confirmSwitch) {
            Button("取消", role: .cancel) {}
            Button("结束定位并检查") {
                guard flow.ordinaryLive else { flow.message = "当前会话已变化，请重试。"; return }
                begin(replacingLive: true)
            }
        }
        .onChange(of: survey.isRunning) { _ in flow.checkForStop() }
        .onChange(of: magnetic.phase) { _ in flow.checkForStop() }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                if flow.checking { flow.cancelCheck() }
                if flow.recording != nil { flow.stop(); flow.message = "已转入后台，相机录制结束。请核对此趟是否走完。" }
            }
        }
    }

    private var planPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.l) {
                if let message = flow.message { ErrorBanner(message: message) }
                if let entry = flow.selected {
                    DSCard(title: entry.plan.segment, systemImage: "repeat", tint: DS.Palette.mapping) {
                        Text(entry.plan.route).font(DS.Typography.callout)
                        Text("计划地图：\(library.entries.first { $0.id == entry.mapID }?.name ?? entry.mapID)")
                            .font(DS.Typography.caption)
                        Text(entry.plan.progressText).font(DS.Typography.headline)
                        Text("其中证据跨 \(entry.plan.evidenceDayCount)/3 天；底图、盲评不算证据。")
                            .font(DS.Typography.caption)
                    }
                    if let next = entry.plan.nextWalk {
                        Text("下一趟：\(next.caption)").font(DS.Typography.headline)
                        Text(next.role == .blind ? "实时定位从任意位置开始。相机只录真值，位置标记不参与定位。"
                             : "采集模式，开启 AR。按相同路段走，在已知位置校正；不要携带磁吸配件。")
                            .font(DS.Typography.callout)
                        if flow.checking {
                            ProgressView("正在检查设备、权限和磁偏置…")
                            Button("取消检查") { flow.cancelCheck() }
                        } else {
                            if flow.ordinaryLive {
                                Text("检查通过后会结束首页的普通定位，为本趟另开会话。").font(DS.Typography.caption)
                            }
                            Button("开始下一趟") {
                                if flow.ordinaryLive && magnetic.navLabel != nil { confirmSwitch = true }
                                else { begin(replacingLive: flow.ordinaryLive) }
                            }
                                .buttonStyle(.dsPrimaryTint(DS.Palette.mapping))
                                .disabled(flow.busy)
                        }
                    }
                    DSCard(title: "本段记录", systemImage: "list.bullet") {
                        ForEach(entry.plan.walks.indices, id: \.self) { index in
                            let walk = entry.plan.walks[index]
                            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                                Label("第 \(index + 1) 趟 · \(walk.caption) · \(walk.status == .done ? "已走" : "待走")",
                                      systemImage: walk.status == .done ? "checkmark.circle.fill" : "circle")
                                if let day = walk.localDay, let part = walk.dayPart, let session = walk.sessionID {
                                    Text("\(day) \(part == .morning ? "上午" : "下午") · \(session)")
                                    if !walk.tags.isEmpty { Text(walk.tags.joined(separator: "、")) }
                                    if !walk.notes.isEmpty { Text(walk.notes) }
                                }
                            }
                            .font(DS.Typography.callout)
                        }
                    }
                }
                if !flow.busy && !flow.loadFailed { segmentPicker }
                Text("每段 1 趟底图、4 趟证据、1 趟盲评。复走会话文件不自动上传；完成计划不等于通过离线质检。")
                    .font(DS.Typography.caption).foregroundStyle(DS.Palette.textSecondary)
            }
            .padding(DS.Spacing.l)
        }
        .background(DS.Palette.background.ignoresSafeArea())
    }

    @ViewBuilder private var segmentPicker: some View {
        if !flow.entries.isEmpty {
            Menu("切换路段") {
                ForEach(flow.entries) { e in Button("\(e.plan.route) · \(e.plan.segment)") { flow.select(e.id) } }
            }
        }
        if flow.entries.isEmpty || addSegment {
            DSCard(title: "在当前地图新建路段", systemImage: "map") {
                TextField("路线名（例如：办公室环线）", text: $route)
                TextField("路段名（例如：北走廊往返）", text: $segment)
                Text("先约定正向；计划会逐趟交替正向与反向。").font(DS.Typography.caption)
                Button("保存路段") {
                    flow.create(route: route, segment: segment)
                    if flow.message == nil { route = ""; segment = ""; addSegment = false }
                }.buttonStyle(.dsSecondaryTint(DS.Palette.mapping))
            }.textFieldStyle(.roundedBorder)
        } else { Button("新建路段") { addSegment = true } }
    }

    private func begin(replacingLive: Bool) {
        anchorCount = 0
        Task { await flow.start(replacingOrdinaryLive: replacingLive) }
    }

    private func blindRecording(_ run: RewalkRecording) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.m) {
            Text("经过相距至少 5 米的两个已知点时，分别站定并长按地图标记。仅记录真值，不修正定位。")
                .font(DS.Typography.callout)
            MapCanvas(map: AppEngines.shared.canvasMap, showFingerprints: false, onLongPress: { point in
                do {
                    try run.markTruth(at: point)
                    anchorCount = run.truthAnchorCount
                    flow.message = nil
                    Haptics.success()
                } catch { flow.message = error.localizedDescription }
            }, productStyle: true)
            Text("已记录 \(anchorCount) 个真值点").font(DS.Typography.headline)
            if let error = flow.message { ErrorBanner(message: error) }
            Button("结束本趟") { flow.stop() }.buttonStyle(.dsSecondaryTint(DS.Palette.mapping))
        }.padding(DS.Spacing.l)
    }
}

private extension RewalkWalk {
    var caption: String {
        let label: String
        switch role { case .base: label = "底图采集"; case .evidence: label = "证据采集"; case .blind: label = "盲评定位" }
        return label + " · " + (direction == .forward ? "正向" : "反向")
    }
}

private extension RewalkPlan {
    var progressText: String {
        var parts = ["本段 \(doneCount)/\(walks.count)", "已走 \(dayCount) 天"]
        if !evidenceDayParts.contains(.morning) { parts.append("缺上午") }
        if !evidenceDayParts.contains(.afternoon) { parts.append("缺下午") }
        if isComplete { parts.append("已完成") }
        return parts.joined(separator: "、")
    }
}

@MainActor
private struct RewalkCalibrationSheet: ViewModifier {
    @ObservedObject var center: MagCalibrationCenter
    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: $center.presented) { MagCalibrationView(center: center) }
    }
}

@MainActor
private struct RewalkNotes: View {
    @ObservedObject var flow: RewalkCoordinator
    @State private var selected: Set<String> = []
    @State private var note = ""
    @State private var discard = false
    private let tags = ["补货", "家具移动", "人多", "推车", "磁吸配件", "无变化"]

    var body: some View {
        NavigationStack {
            Form {
                if let p = flow.pending, let plan = flow.selected?.plan {
                    Section("本趟") {
                        Text("\(plan.route) · \(plan.segment) · \(plan.nextWalk?.caption ?? "")")
                        Text(p.startedAt, style: .date) + Text("  ") + Text(p.startedAt, style: .time)
                        Text(p.sessionID).font(DS.Typography.caption)
                    }
                }
                Section("现场变化（可多选）") {
                    ForEach(tags, id: \.self) { tag in
                        Button {
                            if selected.contains(tag) { selected.remove(tag) }
                            else if tag == "无变化" { selected = [tag] }
                            else { selected.remove("无变化"); selected.insert(tag) }
                        } label: {
                            Label(tag, systemImage: selected.contains(tag) ? "checkmark.circle.fill" : "circle")
                        }
                    }
                    TextField("备注（可选，例如：哪段改道或遮挡）", text: $note, axis: .vertical)
                }
                if let message = flow.message { ErrorBanner(message: message) }
                Button("保存并计入本段") { flow.save(tags: tags.filter { selected.contains($0) }, note: note) }
                    .buttonStyle(.dsPrimaryTint(DS.Palette.mapping)).disabled(selected.isEmpty)
                Button("本趟不计，保留原始文件", role: .destructive) { discard = true }
            }
            .navigationTitle("结束后补记")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("本趟不计入进度？", isPresented: $discard, titleVisibility: .visible) {
                Button("不计入，下次重走", role: .destructive) { flow.discardPending() }
                Button("继续补记", role: .cancel) {}
            }
        }
    }
}
