import Foundation
import UIKit

/// 实时定位会话的上传：原来只在「停止定位」时整段上传一次。
/// 顾客导航打开就自动定位、几乎从不点停止，切走 / 被系统杀掉后整段就丢了（12-09 17:00 倒走实测，后台只有日志没有会话）。
/// 现在：
/// - 走着的时候定期、导航结束 / 到达时、App 退到后台时，把还在写的会话目录打包传一份（同名覆盖，后台总是最新一份，meta 里 in_progress = true）；
/// - 停止时照常传完整的一份（覆盖前面的）；
/// - 开始定位时，把本机最近 7 天里后台没有的实时定位会话补传上去（上次没停就被杀掉的那段）。
/// 只上传，不改定位。连着后台（Telemetry.enabled）才传。
@MainActor
final class LiveSessionUploader {
    static let shared = LiveSessionUploader()

    /// 上传排成一队：同一个目录打包用同一个临时 zip 名，不能并发
    private var chain: Task<Void, Never>?
    private var busy = false
    private var recovering = false

    static var tracksRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mag-tracks", isDirectory: true)
    }

    /// 会话目录里放一份最新的 track.csv（轨迹文件在 mag-tracks/ 下，和目录同名）
    nonisolated static func copyTrack(into dir: URL) {
        let stem = String(dir.lastPathComponent.dropLast("_files".count))
        let src = dir.deletingLastPathComponent().appendingPathComponent(stem + ".csv")
        guard FileManager.default.fileExists(atPath: src.path) else { return }
        let dst = dir.appendingPathComponent("track.csv")
        try? FileManager.default.removeItem(at: dst)
        try? FileManager.default.copyItem(at: src, to: dst)
    }

    /// 中途存档：正在传就跳过这一次（下一次会带上更多数据）
    func checkpoint(dir: URL, reason: String, prepare: @escaping @Sendable () async -> Void) {
        guard Telemetry.shared.enabled, !busy else { return }
        enqueue(dir: dir, label: "中途存档（\(reason)）", prepare: prepare)
    }

    /// 停止时的完整上传：排在正在进行的上传后面，一定执行
    func finalUpload(dir: URL) async -> Bool {
        await chain?.value
        return await Self.send(dir: dir, label: "结束")
    }

    private func enqueue(dir: URL, label: String, prepare: @escaping @Sendable () async -> Void) {
        let prev = chain
        busy = true
        chain = Task { [weak self] in
            await prev?.value
            await prepare()
            _ = await Self.send(dir: dir, label: label)
            self?.busy = false
        }
    }

    /// 打包上传；退到后台时向系统要一点时间把这次传完
    private static func send(dir: URL, label: String) async -> Bool {
        let bg = UIApplication.shared.beginBackgroundTask(withName: "live-upload") {}
        defer { if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) } }
        let ok = await Telemetry.shared.upload(sessionDir: dir)
        AppLog.i("后台", "实时定位会话\(label)：\(dir.lastPathComponent) \(ok ? "已上传" : "上传失败")")
        return ok
    }

    /// 补传：本机最近 7 天的实时定位会话里，后台还没有的
    func recoverMissing(excluding current: URL?) {
        guard Telemetry.shared.enabled, !recovering, let r = Telemetry.shared.sessionsRequest() else { return }
        recovering = true
        let prev = chain
        chain = Task { [weak self] in
            await prev?.value
            defer { self?.recovering = false }
            guard let res = try? await URLSession.shared.data(for: r),
                  (res.1 as? HTTPURLResponse)?.statusCode == 200,
                  let arr = try? JSONSerialization.jsonObject(with: res.0) as? [[String: Any]] else { return }
            var have = Set<String>()
            for o in arr {
                if let k = o["key"] as? String {
                    have.insert(k.replacingOccurrences(of: "sessions/", with: "").replacingOccurrences(of: ".zip", with: ""))
                }
            }
            for d in Self.localLiveDirs(maxAgeDays: 7) where d.lastPathComponent != current?.lastPathComponent
                && !have.contains(d.lastPathComponent) {
                Self.copyTrack(into: d)
                _ = await Self.send(dir: d, label: "补传")
            }
        }
    }

    private static func localLiveDirs(maxAgeDays: Double) -> [URL] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: tracksRoot, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let cutoff = Date().addingTimeInterval(-maxAgeDays * 86_400)
        return dirs.filter { d in
            guard d.lastPathComponent.hasPrefix("mag_"), d.lastPathComponent.hasSuffix("_files"),
                  !RewalkRecording.isReserved(d),
                  let data = try? Data(contentsOf: d.appendingPathComponent("meta.json")),
                  let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  meta["live"] as? Bool == true else { return false }
            let m = (try? d.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return m >= cutoff
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
