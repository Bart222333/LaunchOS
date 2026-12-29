import Foundation

/// 显示模式
enum DisplayMode: String, Codable, CaseIterable {
    case window
    case fullScreen

    var title: String {
        switch self {
        case .window: return "窗口模式"
        case .fullScreen: return "全屏模式"
        }
    }
}

/// 排序方式（阶段 1 默认按布局顺序，阶段 2 扩展使用频率排序）
enum SortMode: String, Codable, CaseIterable {
    case custom
    case name
    case frequency

    var title: String {
        switch self {
        case .custom: return "自定义"
        case .name: return "按名称"
        case .frequency: return "按使用频率"
        }
    }
}

/// 启动台本地配置
struct LaunchSettings: Codable, Equatable {
    var displayMode: DisplayMode = .fullScreen
    var columns: Int = 7
    var rows: Int = 5
    var iconSize: Double = 120
    var showMenuBarIcon: Bool = true
    var preventClickEmptyDismiss: Bool = false
    var showHiddenApps: Bool = false
    var blurWallpaper: Bool = true
    var enableTrackpadPinch: Bool = false // 默认关闭且仅在面板已显示时响应本地捏合/外扩，避免浏览器双指缩放误触
    var sortMode: SortMode = .custom
    var hotKeyCode: UInt32 = 118          // 默认 F4 (kVK_F4)
    var hotKeyModifiers: UInt32 = 0       // 无修饰键
    var enableVgnMacroHotKeys: Bool = false // 外接键盘板载宏兼容（⌃⌥⇧L / ⌃⌘⇧L，默认关闭防冲突）

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        displayMode = try c.decodeIfPresent(DisplayMode.self, forKey: .displayMode) ?? .fullScreen
        columns = try c.decodeIfPresent(Int.self, forKey: .columns) ?? 7
        rows = try c.decodeIfPresent(Int.self, forKey: .rows) ?? 5
        iconSize = try c.decodeIfPresent(Double.self, forKey: .iconSize) ?? 120
        showMenuBarIcon = try c.decodeIfPresent(Bool.self, forKey: .showMenuBarIcon) ?? true
        preventClickEmptyDismiss = try c.decodeIfPresent(Bool.self, forKey: .preventClickEmptyDismiss) ?? false
        showHiddenApps = try c.decodeIfPresent(Bool.self, forKey: .showHiddenApps) ?? false
        blurWallpaper = try c.decodeIfPresent(Bool.self, forKey: .blurWallpaper) ?? true
        enableTrackpadPinch = try c.decodeIfPresent(Bool.self, forKey: .enableTrackpadPinch) ?? false
        sortMode = try c.decodeIfPresent(SortMode.self, forKey: .sortMode) ?? .custom
        hotKeyCode = try c.decodeIfPresent(UInt32.self, forKey: .hotKeyCode) ?? 118
        hotKeyModifiers = try c.decodeIfPresent(UInt32.self, forKey: .hotKeyModifiers) ?? 0
        enableVgnMacroHotKeys = try c.decodeIfPresent(Bool.self, forKey: .enableVgnMacroHotKeys) ?? false
    }

    var itemsPerPage: Int {
        max(1, columns * rows)
    }

    mutating func clamp() {
        columns = min(max(columns, 5), 10)
        rows = min(max(rows, 4), 7)
        iconSize = min(max(iconSize, 52), 160)
    }
}
