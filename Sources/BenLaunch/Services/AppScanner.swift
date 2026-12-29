import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 高性能应用扫描与异步 LRU 图标缓存引擎：
/// - 扫描阶段仅读取 Contents/Info.plist（不初始化完整 Bundle 对象），速度提升数倍
/// - 启动即加载磁盘元数据缓存（apps-cache.json），后台异步增量刷新
/// - 图标采用带字节容量上限的 LRU 内存缓存 + 后台并发渲染，杜绝主线程卡顿
final class AppScanner {
    static let shared = AppScanner()

    private let iconCache = NSCache<NSString, NSImage>()
    /// 受控并发队列（6 并发）：避免一次性涌入上百线程抢占 IconServices XPC 锁导致整体卡死
    private let iconLoadQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "local.bart222.benlaunch.icon-render"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 6
        return q
    }()
    private let inflightLock = NSLock()
    private var inflightCallbacks: [NSString: [(NSImage) -> Void]] = [:]
    private var inflightOperations: [NSString: BlockOperation] = [:]
    private let diskIconCacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = base.appendingPathComponent("local.bart222.BenLaunch/icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private let selfBundleID = Bundle.main.bundleIdentifier ?? "local.bart222.BenLaunch"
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
            self.pruneOrphanDiskIconCache(validApps: sorted)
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
        let modStamp = Self.readModificationStamp(for: url)

        return AppItem(
            id: id,
            url: url,
            name: displayName,
            englishName: englishName,
            bundleID: bundleID,
            pinyinFull: pinyin.full,
            pinyinInitials: pinyin.initials,
            modificationStamp: modStamp
        )
    }

    private static func readModificationStamp(for url: URL) -> Int {
        Int((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0)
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

    private func cacheKey(for item: AppItem, pixelSize: Int) -> NSString {
        // 直接使用扫描阶段已缓存的 modificationStamp，严禁在主线程同步调 resourceValues 引发挂载卷阻塞
        let bucket = pixelSize <= 96 ? 128 : 256
        let stamp = item.modificationStamp ?? 0
        return "\(item.id)|\(item.path)|\(stamp)|\(bucket)" as NSString
    }

    /// 清空内存图标缓存（供手动刷新列表时强制重读图标）
    func clearMemoryIconCache() {
        iconCache.removeAllObjects()
    }

    /// 命中内存 LRU 缓存时立刻返回，未命中返回 nil（不阻塞主线程）
    func cachedIcon(for item: AppItem, pixelSize: Int) -> NSImage? {
        iconCache.object(forKey: cacheKey(for: item, pixelSize: pixelSize))
    }

    /// 同步获取（仅用于后台线程或文件夹缩略图渲染）
    func icon(for item: AppItem, pixelSize: Int) -> NSImage {
        let bucket = pixelSize <= 96 ? 128 : 256
        let key = cacheKey(for: item, pixelSize: bucket)
        if let cached = iconCache.object(forKey: key) {
            return cached
        }
        let rendered = loadFromDiskOrRasterize(for: item, pixelSize: bucket)
        let cost = bucket * bucket * 4
        iconCache.setObject(rendered, forKey: key, cost: cost)
        return rendered
    }

    /// 异步加载并缓存高清图标，支持优先级调度与同 key 请求合并，完成后在主线程回调
    func loadIconAsync(
        for item: AppItem,
        pixelSize: Int,
        priority: Operation.QueuePriority = .normal,
        completion: @escaping (NSImage) -> Void
    ) {
        let bucket = pixelSize <= 96 ? 128 : 256
        let key = cacheKey(for: item, pixelSize: bucket)
        if let cached = iconCache.object(forKey: key) {
            completion(cached)
            return
        }

        inflightLock.lock()
        if var existing = inflightCallbacks[key] {
            existing.append(completion)
            inflightCallbacks[key] = existing
            // 若新请求优先级更高（例如用户刚翻到该页），直接提升在途任务优先级
            if let op = inflightOperations[key], priority.rawValue > op.queuePriority.rawValue {
                op.queuePriority = priority
            }
            inflightLock.unlock()
            return
        }
        inflightCallbacks[key] = [completion]
        let capturedItem = item
        let op = BlockOperation { [weak self] in
            guard let self = self else { return }
            let rendered = self.loadFromDiskOrRasterize(for: capturedItem, pixelSize: bucket)
            let cost = bucket * bucket * 4
            self.iconCache.setObject(rendered, forKey: key, cost: cost)

            self.inflightLock.lock()
            let callbacks = self.inflightCallbacks.removeValue(forKey: key) ?? []
            self.inflightOperations.removeValue(forKey: key)
            self.inflightLock.unlock()

            DispatchQueue.main.async {
                for cb in callbacks {
                    cb(rendered)
                }
            }
        }
        op.queuePriority = priority
        inflightOperations[key] = op
        inflightLock.unlock()

        iconLoadQueue.addOperation(op)
    }

    func preloadIcons(for items: [AppItem]) {
        for (idx, item) in items.enumerated() {
            let prio: Operation.QueuePriority = idx < 35 ? .high : .veryLow
            loadIconAsync(for: item, pixelSize: 256, priority: prio) { _ in }
        }
    }

    // MARK: - 磁盘缩略图缓存（path + mtime 自动失效，冷启动免 IconServices 解码）

    private func diskCacheFileName(for item: AppItem, pixelSize: Int) -> String {
        let mtime = item.modificationStamp ?? Self.readModificationStamp(for: item.url)
        let digest = SHA256.hash(data: Data("\(item.path)|\(mtime)|\(pixelSize)".utf8))
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "\(hex).png"
    }

    private func loadFromDiskOrRasterize(for item: AppItem, pixelSize: Int) -> NSImage {
        // 临时路径搜索项（"path:..."）仅在内存渲染，绝不写入磁盘图标缓存目录防污染
        if item.isPathResult {
            return Self.rasterizeIcon(forFile: item.path, pixelSize: pixelSize)
        }

        let fileURL = diskIconCacheDir.appendingPathComponent(diskCacheFileName(for: item, pixelSize: pixelSize))
        if let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
            return NSImage(cgImage: cg, size: NSSize(width: CGFloat(pixelSize), height: CGFloat(pixelSize)))
        }

        let rendered = Self.rasterizeIcon(forFile: item.path, pixelSize: pixelSize)
        var rect = NSRect(origin: .zero, size: NSSize(width: CGFloat(pixelSize), height: CGFloat(pixelSize)))
        if let cg = rendered.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
            let tmpURL = diskIconCacheDir.appendingPathComponent(".\(UUID().uuidString).tmp.png")
            if let dest = CGImageDestinationCreateWithURL(tmpURL as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, cg, nil)
                if CGImageDestinationFinalize(dest) {
                    _ = try? FileManager.default.replaceItemAt(fileURL, withItemAt: tmpURL)
                } else {
                    try? FileManager.default.removeItem(at: tmpURL)
                }
            }
        }
        return rendered
    }

    /// 每次全量扫描完成后在后台清理已卸载或旧版本的孤儿磁盘图标缓存
    private func pruneOrphanDiskIconCache(validApps: [AppItem]) {
        DispatchQueue.global(qos: .background).async { [weak self] in
            guard let self = self else { return }
            var validNames = Set<String>()
            validNames.reserveCapacity(validApps.count * 2)
            for app in validApps where !app.isPathResult {
                validNames.insert(self.diskCacheFileName(for: app, pixelSize: 256))
                validNames.insert(self.diskCacheFileName(for: app, pixelSize: 128))
            }
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: self.diskIconCacheDir, includingPropertiesForKeys: nil) else {
                return
            }
            for file in files where file.pathExtension == "png" {
                if !validNames.contains(file.lastPathComponent) {
                    try? fm.removeItem(at: file)
                }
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
