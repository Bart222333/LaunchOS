import AppKit
import Foundation

/// 高性能应用扫描与异步 LRU 图标缓存引擎：
/// - 扫描阶段仅读取 Contents/Info.plist（不初始化完整 Bundle 对象），速度提升数倍
/// - 启动即加载磁盘元数据缓存（apps-cache.json），后台异步增量刷新
/// - 图标采用带字节容量上限的 LRU 内存缓存 + 后台并发渲染，杜绝主线程卡顿
final class AppScanner {
    static let shared = AppScanner()

    private let iconCache = NSCache<NSString, NSImage>()
    private let iconRenderQueue = DispatchQueue(
        label: "local.bart222.launchos.icon-render",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let selfBundleID = Bundle.main.bundleIdentifier ?? "local.bart222.LaunchOS"
    private var directoryWatchSources: [DispatchSourceFileSystemObject] = []
    private var directoryWatchWorkItem: DispatchWorkItem?

    private init() {
        iconCache.countLimit = 600
        // 约 96MB 高清图标 LRU 上限，内存紧张时自动按 LRU 驱逐
        iconCache.totalCostLimit = 96 * 1024 * 1024
    }

    var searchDirectories: [URL] {
        let fm = FileManager.default
        return [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]
    }

    /// 监听应用目录变化（安装 / 删除 / 重命名 .app），防抖后自动通知刷新
    func startWatchingDirectories(onChange: @escaping () -> Void) {
        stopWatchingDirectories()
        let fm = FileManager.default
        var watchDirs = searchDirectories
        watchDirs.append(URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true))

        for dir in watchDirs {
            guard fm.fileExists(atPath: dir.path) else { continue }
            let fd = open(dir.path, O_EVTONLY)
            guard fd >= 0 else { continue }

            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .delete, .rename, .extend],
                queue: DispatchQueue.global(qos: .utility)
            )
            source.setEventHandler { [weak self] in
                guard let self = self else { return }
                self.directoryWatchWorkItem?.cancel()
                let work = DispatchWorkItem {
                    DispatchQueue.main.async {
                        onChange()
                    }
                }
                self.directoryWatchWorkItem = work
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.6, execute: work)
            }
            source.setCancelHandler {
                close(fd)
            }
            source.resume()
            directoryWatchSources.append(source)
        }
    }

    func stopWatchingDirectories() {
        directoryWatchWorkItem?.cancel()
        directoryWatchWorkItem = nil
        directoryWatchSources.forEach { $0.cancel() }
        directoryWatchSources.removeAll()
    }

    /// 异步扫描所有已安装的 .app（仅解析 Info.plist）
    func scanApps(completion: @escaping ([AppItem]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            var found: [String: AppItem] = [:]

            for root in self.searchDirectories {
                guard fm.fileExists(atPath: root.path) else { continue }
                self.collectApps(in: root, depth: 0, maxDepth: 2, result: &found)
            }

            let sorted = found.values.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            PersistenceStore.shared.saveAppsCache(sorted)
            DispatchQueue.main.async {
                completion(sorted)
            }
        }
    }

    private func collectApps(in dir: URL, depth: Int, maxDepth: Int, result: inout [String: AppItem]) {
        guard depth <= maxDepth else { return }
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for url in children {
            let ext = url.pathExtension.lowercased()
            if ext == "app" {
                guard let item = makeAppItemFast(from: url) else { continue }
                if result[item.id] == nil {
                    result[item.id] = item
                }
                continue
            }

            // 递归扫描如 /System/Applications/Utilities 等子目录（不进入 .app 内部）
            if let values = try? url.resourceValues(forKeys: [.isDirectoryKey]),
               values.isDirectory == true,
               ext != "app",
               ext != "pkg" {
                collectApps(in: url, depth: depth + 1, maxDepth: maxDepth, result: &result)
            }
        }
    }

    /// 轻量级解析：直接读取 Contents/Info.plist，避免构造重量级 Bundle 对象
    private func makeAppItemFast(from url: URL) -> AppItem? {
        let infoURL = url.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: infoURL),
              let raw = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
              let dict = raw as? [String: Any] else {
            return nil
        }

        // 跳过没有可执行入口的空壳包；部分应用（如 Muse）Info.plist 未写 CFBundleExecutable，
        // 兜底检查 Contents/MacOS/ 下是否存在真实可执行文件。
        let executable = (dict["CFBundleExecutable"] as? String) ?? ""
        if executable.isEmpty {
            let macosDir = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: macosDir.path)) ?? []
            let hasExecutable = entries.contains { name in
                FileManager.default.isExecutableFile(atPath: macosDir.appendingPathComponent(name).path)
            }
            guard hasExecutable else { return nil }
        }

        let bundleID = dict["CFBundleIdentifier"] as? String
        if let bid = bundleID, bid == selfBundleID {
            return nil
        }

        let englishName = url.deletingPathExtension().lastPathComponent
        let plistName = (dict["CFBundleDisplayName"] as? String)
            ?? (dict["CFBundleName"] as? String)
            ?? englishName

        let localizedPlistName = Self.readChineseLocalizedName(in: url) ?? plistName
        let displayName = AppNameLocalizer.localizedName(
            bundleID: bundleID,
            url: url,
            fallbackName: localizedPlistName,
            englishName: englishName
        )
        let pinyin = PinyinMatcher.makePinyinIndex(for: "\(displayName) \(localizedPlistName) \(englishName)")
        let id = bundleID ?? url.path

        return AppItem(
            id: id,
            url: url,
            name: displayName,
            englishName: englishName,
            bundleID: bundleID,
            pinyinFull: pinyin.full,
            pinyinInitials: pinyin.initials
        )
    }

    private static func readChineseLocalizedName(in appURL: URL) -> String? {
        let candidates = [
            "Contents/Resources/zh_CN.lproj/InfoPlist.strings",
            "Contents/Resources/zh-Hans.lproj/InfoPlist.strings",
            "Contents/Resources/zh_Hans.lproj/InfoPlist.strings"
        ]
        for rel in candidates {
            let stringsURL = appURL.appendingPathComponent(rel)
            guard let data = try? Data(contentsOf: stringsURL),
                  let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                  let dict = raw as? [String: Any] else {
                continue
            }
            if let name = (dict["CFBundleDisplayName"] as? String) ?? (dict["CFBundleName"] as? String),
               !name.isEmpty {
                return name
            }
        }
        return nil
    }

    // MARK: - 异步 LRU 高清图标缓存

    private func cacheKey(path: String, pixelSize: Int) -> NSString {
        // 统一按 256 / 128 分桶缓存，避免图标大小微调时缓存抖动
        let bucket = pixelSize <= 96 ? 128 : 256
        return "\(path)|\(bucket)" as NSString
    }

    /// 命中内存 LRU 缓存时立刻返回，未命中返回 nil（不阻塞主线程）
    func cachedIcon(for item: AppItem, pixelSize: Int) -> NSImage? {
        iconCache.object(forKey: cacheKey(path: item.path, pixelSize: pixelSize))
    }

    /// 同步获取（仅用于后台线程或文件夹缩略图渲染）
    func icon(for item: AppItem, pixelSize: Int) -> NSImage {
        let bucket = pixelSize <= 96 ? 128 : 256
        let key = cacheKey(path: item.path, pixelSize: bucket)
        if let cached = iconCache.object(forKey: key) {
            return cached
        }
        let rendered = Self.rasterizeIcon(forFile: item.path, pixelSize: bucket)
        let cost = bucket * bucket * 4
        iconCache.setObject(rendered, forKey: key, cost: cost)
        return rendered
    }

    /// 异步加载并缓存高清图标，完成后在主线程回调
    func loadIconAsync(for item: AppItem, pixelSize: Int, completion: @escaping (NSImage) -> Void) {
        let bucket = pixelSize <= 96 ? 128 : 256
        let key = cacheKey(path: item.path, pixelSize: bucket)
        if let cached = iconCache.object(forKey: key) {
            completion(cached)
            return
        }
        let path = item.path
        iconRenderQueue.async { [weak self] in
            let rendered = Self.rasterizeIcon(forFile: path, pixelSize: bucket)
            let cost = bucket * bucket * 4
            self?.iconCache.setObject(rendered, forKey: key, cost: cost)
            DispatchQueue.main.async {
                completion(rendered)
            }
        }
    }

    func preloadIcons(for items: [AppItem]) {
        iconRenderQueue.async { [weak self] in
            guard let self = self else { return }
            for item in items.prefix(42) {
                _ = self.icon(for: item, pixelSize: 256)
            }
        }
    }

    private static func rasterizeIcon(forFile path: String, pixelSize: Int) -> NSImage {
        let source = NSWorkspace.shared.icon(forFile: path)
        let targetSize = NSSize(width: CGFloat(pixelSize), height: CGFloat(pixelSize))
        var rect = NSRect(origin: .zero, size: targetSize)
        if let cg = source.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
            return NSImage(cgImage: cg, size: targetSize)
        }
        source.size = targetSize
        return source
    }
}
