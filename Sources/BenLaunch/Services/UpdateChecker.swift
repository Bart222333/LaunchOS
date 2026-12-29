import AppKit
import Foundation

/// 轻量级更新检查器：读取公开的 app-updates 清单（versions.json），源码仓库可保持私有
final class UpdateChecker {
    static let shared = UpdateChecker()

    private let appKey = "BenLaunch"
    private let manifestURL = URL(string: "https://raw.githubusercontent.com/Bart222333/app-updates/main/versions.json")!
    private let lastCheckKey = "BenLaunch.UpdateChecker.lastCheckTimestamp"
    private let autoCheckInterval: TimeInterval = 24 * 60 * 60
    private var isChecking = false

    private struct Manifest: Decodable {
        let apps: [String: AppRelease]
    }

    struct AppRelease: Decodable {
        let version: String
        let build: Int?
        let release_date: String?
        let notes: String?
        let download_url: String?
    }

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    var currentBuild: Int {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return Int(raw) ?? 0
    }

    /// 启动时静默检查（每 24 小时最多一次，仅发现新版本时提示）
    func checkInBackgroundIfNeeded() {
        let last = UserDefaults.standard.double(forKey: lastCheckKey)
        if Date().timeIntervalSince1970 - last < autoCheckInterval {
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.check(interactive: false)
        }
    }

    /// 手动或静默检查更新
    func check(interactive: Bool) {
        guard !isChecking else { return }
        isChecking = true

        var req = URLRequest(url: manifestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.setValue("BenLaunch/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isChecking = false

                if let error = error {
                    if interactive {
                        self.showInfoAlert(
                            title: "检查更新失败",
                            message: "无法连接到更新服务器：\(error.localizedDescription)"
                        )
                    }
                    return
                }

                guard let http = response as? HTTPURLResponse,
                      (200...299).contains(http.statusCode),
                      let data = data,
                      let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
                      let latest = manifest.apps[self.appKey] ?? manifest.apps["LaunchOS"] else {
                    if interactive {
                        self.showInfoAlert(
                            title: "检查更新失败",
                            message: "更新清单格式异常或暂不可用，请稍后重试。"
                        )
                    }
                    return
                }

                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: self.lastCheckKey)

                if self.isNewer(remoteVersion: latest.version, remoteBuild: latest.build) {
                    self.showUpdateAvailableAlert(latest)
                } else if interactive {
                    self.showInfoAlert(
                        title: "已是最新版本",
                        message: "当前 BenLaunch v\(self.currentVersion)（Build \(self.currentBuild)）已是最新版本。"
                    )
                }
            }
        }.resume()
    }

    private func isNewer(remoteVersion: String, remoteBuild: Int?) -> Bool {
        let cmp = compareSemver(remoteVersion, currentVersion)
        if cmp != 0 {
            return cmp > 0
        }
        if let rb = remoteBuild {
            return rb > currentBuild
        }
        return false
    }

    private func compareSemver(_ a: String, _ b: String) -> Int {
        func normalize(_ raw: String) -> [Int] {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
            let core = s.split(separator: "-", maxSplits: 1).first.map(String.init) ?? s
            var parts = core.split(separator: ".").map { Int($0) ?? 0 }
            while parts.count > 1 && parts.last == 0 { parts.removeLast() }
            return parts.isEmpty ? [0] : parts
        }
        let pa = normalize(a)
        let pb = normalize(b)
        let count = max(pa.count, pb.count)
        for i in 0..<count {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb ? 1 : -1 }
        }
        return 0
    }

    private func showUpdateAvailableAlert(_ release: AppRelease) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "发现 BenLaunch 新版本 v\(release.version)"
        var details = "当前版本：v\(currentVersion)\n最新版本：v\(release.version)"
        if let date = release.release_date, !date.isEmpty {
            details += "（\(date)）"
        }
        if let notes = release.notes, !notes.isEmpty {
            details += "\n\n更新内容：\n\(notes)"
        }
        alert.informativeText = details
        alert.addButton(withTitle: "前往下载")
        alert.addButton(withTitle: "稍后再说")

        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn,
           let urlStr = release.download_url,
           let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
        }
    }

    private func showInfoAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
