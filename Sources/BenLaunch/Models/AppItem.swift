import AppKit

/// 单个已安装应用的描述信息（支持 Codable 持久化扫描缓存，实现零等待冷启动）
struct AppItem: Identifiable, Hashable, Codable {
    let id: String              // 优先使用 bundleIdentifier，否则回退为路径
    let url: URL
    let name: String            // 本地化显示名
    let englishName: String     // 英文/原始文件名（便于搜索）
    let bundleID: String?
    let pinyinFull: String      // 全拼（小写无空格）
    let pinyinInitials: String  // 拼音首字母（小写）
    var modificationStamp: Int? = nil

    /// 文件夹子项目；非 nil 表示该条目是「文件夹」而非普通应用
    var folderItems: [AppItem]? = nil

    var isFolder: Bool { folderItems != nil }
    var isPathResult: Bool { id.hasPrefix("path:") }

    var path: String { url.path }
}
