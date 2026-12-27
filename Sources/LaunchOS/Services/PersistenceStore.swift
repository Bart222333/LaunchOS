import Foundation

/// 本地 JSON 持久化仓库（~/Library/Application Support/local.bart222.LaunchOS/）
final class PersistenceStore {
    static let shared = PersistenceStore()

    let baseDirectory: URL
    let settingsURL: URL
    let layoutURL: URL
    let appsCacheURL: URL

    private let ioQueue = DispatchQueue(label: "local.bart222.LaunchOS.persistence", qos: .utility)

    private init() {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.baseDirectory = appSupport.appendingPathComponent("local.bart222.LaunchOS", isDirectory: true)
        self.settingsURL = baseDirectory.appendingPathComponent("settings.json")
        self.layoutURL = baseDirectory.appendingPathComponent("layout.json")
        self.appsCacheURL = baseDirectory.appendingPathComponent("apps-cache.json")
        try? fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
    }

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    func loadSettings() -> LaunchSettings {
        guard let data = try? Data(contentsOf: settingsURL),
              var decoded = try? JSONDecoder().decode(LaunchSettings.self, from: data) else {
            return LaunchSettings()
        }
        decoded.clamp()
        return decoded
    }

    func saveSettings(_ settings: LaunchSettings) {
        var copy = settings
        copy.clamp()
        guard let data = try? Self.makeEncoder().encode(copy) else { return }
        try? data.write(to: settingsURL, options: .atomic)
    }

    func loadLayout() -> LaunchLayout {
        guard let data = try? Data(contentsOf: layoutURL),
              let decoded = try? JSONDecoder().decode(LaunchLayout.self, from: data) else {
            return LaunchLayout()
        }
        return decoded
    }

    func saveLayout(_ layout: LaunchLayout) {
        guard let data = try? Self.makeEncoder().encode(layout) else { return }
        try? data.write(to: layoutURL, options: .atomic)
    }

    func loadAppsCache() -> [AppItem] {
        guard let data = try? Data(contentsOf: appsCacheURL),
              let decoded = try? JSONDecoder().decode([AppItem].self, from: data) else {
            return []
        }
        return decoded
    }

    func saveAppsCache(_ apps: [AppItem]) {
        ioQueue.async { [appsCacheURL] in
            guard let data = try? Self.makeEncoder().encode(apps) else { return }
            try? data.write(to: appsCacheURL, options: .atomic)
        }
    }
}
