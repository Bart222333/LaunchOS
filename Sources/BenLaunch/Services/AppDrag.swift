import AppKit

/// 应用图标拖拽的公共约定：pasteboard 类型与读取工具
enum AppDrag {
    static let appIDType = NSPasteboard.PasteboardType("local.bart222.benlaunch.appid")

    static func appID(from pasteboard: NSPasteboard) -> String? {
        pasteboard.string(forType: appIDType) ?? pasteboard.string(forType: .string)
    }
}