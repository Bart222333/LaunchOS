import AppKit

/// 对齐系统启动台的应用显示名称与轻量字重；搜索仍保留原始英文名称。
enum AppNameLocalizer {
    private static let localizedNames: [String: String] = [
        "com.apple.MobileSMS": "信息",
        "com.apple.facetime": "FaceTime 通话",
        "com.apple.mail": "邮件",
        "com.apple.maps": "地图",
        "com.apple.photos": "照片",
        "com.apple.findmymac": "查找",
        "com.apple.home": "家庭",
        "com.apple.freeform": "无边记",
        "com.apple.notes": "备忘录",
        "com.apple.journal": "手记",
        "com.apple.reminders": "提醒事项",
        "com.apple.preferences": "系统设置",
        "com.apple.addressbook": "联系人",
        "com.apple.calculator": "计算器",
        "com.apple.ichat": "信息",
        "com.apple.findmy.mac": "查找",
        "com.apple.Magnifier": "放大镜",
    ]

    static func localizedName(bundleID: String?, url: URL, fallbackName: String, englishName: String) -> String {
        if let bid = bundleID, let name = localizedNames[bid] { return name }
        if url.path.hasPrefix("/System/Applications"),
           let name = localizedNames[englishName] { return name }
        return fallbackName
    }

    static func localizedName(for item: AppItem) -> String {
        localizedName(bundleID: item.bundleID, url: item.url, fallbackName: item.name, englishName: item.englishName)
    }

    /// 使用系统字体、居中对齐；仅对系统应用的长标签做少量字距调整。
    static func attributedName(_ name: String) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let text = NSAttributedString(string: name, attributes: [.font: font, .paragraphStyle: paragraph])
        guard name == "FaceTime 通话" else { return text }
        let naturalWidth = text.size().width
        let targetWidth: CGFloat = 103
        let adjustment = (targetWidth - naturalWidth) / CGFloat(name.count)
        return NSAttributedString(string: name, attributes: [
            .font: font, .kern: adjustment, .paragraphStyle: paragraph,
        ])
    }
}