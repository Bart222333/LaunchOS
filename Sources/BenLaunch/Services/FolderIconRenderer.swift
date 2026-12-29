import AppKit

/// 仿 LaunchPad 文件夹图标：圆角半透明底 + 3×3 子应用图标拼贴（带 LRU 内存缓存与后台异步渲染）
enum FolderIconRenderer {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 100
        return c
    }()
    private static let renderQueue = DispatchQueue(
        label: "local.bart222.benlaunch.folder-icon",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static func cacheKey(items: [AppItem], pixelSize: Int) -> NSString {
        let ids = items.prefix(9).map(\.id).joined(separator: ",")
        let bucket = pixelSize <= 96 ? 128 : 256
        return "\(ids)|\(bucket)" as NSString
    }

    static func cachedImage(items: [AppItem], pixelSize: Int) -> NSImage? {
        cache.object(forKey: cacheKey(items: items, pixelSize: pixelSize))
    }

    static func clearCache() {
        cache.removeAllObjects()
    }

    static func loadAsync(items: [AppItem], pixelSize: Int, completion: @escaping (NSImage) -> Void) {
        let key = cacheKey(items: items, pixelSize: pixelSize)
        if let hit = cache.object(forKey: key) {
            completion(hit)
            return
        }
        let subset = Array(items.prefix(9))
        let bucket = pixelSize <= 96 ? 128 : 256
        renderQueue.async {
            let rendered = image(items: subset, pixelSize: bucket)
            cache.setObject(rendered, forKey: key)
            DispatchQueue.main.async {
                completion(rendered)
            }
        }
    }

    static func image(items: [AppItem], pixelSize: Int) -> NSImage {
        let side = CGFloat(max(64, pixelSize))
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(side),
            pixelsHigh: Int(side),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = NSSize(width: side, height: side)

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx

            let tile = side * 0.88
            let offset = (side - tile) / 2
            let bg = NSBezierPath(
                roundedRect: NSRect(x: offset, y: offset, width: tile, height: tile),
                xRadius: tile * 0.23,
                yRadius: tile * 0.23
            )
            NSColor.white.withAlphaComponent(0.16).setFill()
            bg.fill()
            NSColor.white.withAlphaComponent(0.24).setStroke()
            bg.lineWidth = max(1, side * 0.008)
            bg.stroke()

            let cols = 3
            // 独立外边距（13.5%）与内部间距（5.5%），避免角落小图标贴死在圆角边框上
            let inset = tile * 0.135
            let gap = tile * 0.055
            let mini = (tile - inset * 2 - gap * CGFloat(cols - 1)) / CGFloat(cols)
            let miniPx = max(32, Int(mini.rounded()))
            let origin = offset + inset
            var drawn = 0
            for row in 0..<cols {
                let flippedRow = cols - 1 - row
                for col in 0..<cols {
                    guard drawn < items.count else { break }
                    let x = origin + CGFloat(col) * (mini + gap)
                    let y = origin + CGFloat(flippedRow) * (mini + gap)
                    let icon = AppScanner.shared.icon(for: items[drawn], pixelSize: miniPx)
                    icon.draw(in: NSRect(x: x, y: y, width: mini, height: mini))
                    drawn += 1
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        let img = NSImage(size: NSSize(width: side, height: side))
        img.addRepresentation(rep)
        return img
    }
}
