import AppKit
import CoreGraphics

guard CommandLine.arguments.count > 1 else {
    fputs("Usage: make_icon.swift <iconset_dir>\n", stderr)
    exit(1)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1])
let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

func drawIcon(size: Int) -> NSBitmapImageRep {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    // 圆角背景留出标准 macOS 图标内边距
    let inset = s * 0.09
    let bgRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = bgRect.width * 0.225
    let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: cornerRadius, yRadius: cornerRadius)

    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.025), blur: s * 0.05, color: NSColor.black.withAlphaComponent(0.28).cgColor)
    NSColor(calibratedRed: 0.12, green: 0.16, blue: 0.22, alpha: 1.0).setFill()
    bgPath.fill()
    cg.restoreGState()

    cg.saveGState()
    bgPath.addClip()

    // 渐变底色（低饱和度深森林青绿到深石板蓝）
    let colors = [
        NSColor(calibratedRed: 0.15, green: 0.24, blue: 0.30, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.22, green: 0.44, blue: 0.39, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.31, green: 0.60, blue: 0.49, alpha: 1.0).cgColor
    ] as CFArray
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.58, 1.0])!
    cg.drawLinearGradient(
        gradient,
        start: CGPoint(x: bgRect.minX, y: bgRect.minY),
        end: CGPoint(x: bgRect.maxX, y: bgRect.maxY),
        options: []
    )

    // 顶部微光玻璃高光
    let highlightRect = CGRect(x: bgRect.minX, y: bgRect.midY, width: bgRect.width, height: bgRect.height * 0.55)
    let hlColors = [
        NSColor.white.withAlphaComponent(0.20).cgColor,
        NSColor.white.withAlphaComponent(0.0).cgColor
    ] as CFArray
    let hlGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: hlColors, locations: [0.0, 1.0])!
    cg.drawLinearGradient(
        hlGrad,
        start: CGPoint(x: bgRect.midX, y: bgRect.maxY),
        end: CGPoint(x: bgRect.midX, y: highlightRect.minY),
        options: []
    )

    // 3x3 毛玻璃圆角方块矩阵
    let tileArea = bgRect.insetBy(dx: bgRect.width * 0.19, dy: bgRect.height * 0.19)
    let gap = tileArea.width * 0.10
    let tileSize = (tileArea.width - gap * 2) / 3.0
    let tileRadius = tileSize * 0.26

    let tileTints: [NSColor] = [
        NSColor(calibratedRed: 0.98, green: 0.99, blue: 1.00, alpha: 0.92),
        NSColor(calibratedRed: 0.80, green: 0.96, blue: 0.90, alpha: 0.88),
        NSColor(calibratedRed: 0.62, green: 0.88, blue: 0.78, alpha: 0.86),
        NSColor(calibratedRed: 0.88, green: 0.94, blue: 0.98, alpha: 0.85),
        NSColor(calibratedRed: 1.00, green: 1.00, blue: 1.00, alpha: 0.96),
        NSColor(calibratedRed: 0.75, green: 0.93, blue: 0.86, alpha: 0.84),
        NSColor(calibratedRed: 0.72, green: 0.88, blue: 0.94, alpha: 0.82),
        NSColor(calibratedRed: 0.88, green: 0.97, blue: 0.92, alpha: 0.88),
        NSColor(calibratedRed: 0.96, green: 0.98, blue: 0.99, alpha: 0.90)
    ]

    for row in 0..<3 {
        for col in 0..<3 {
            let x = tileArea.minX + CGFloat(col) * (tileSize + gap)
            let y = tileArea.maxY - CGFloat(row + 1) * tileSize - CGFloat(row) * gap
            let rect = CGRect(x: x, y: y, width: tileSize, height: tileSize)
            let path = NSBezierPath(roundedRect: rect, xRadius: tileRadius, yRadius: tileRadius)

            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.02, color: NSColor.black.withAlphaComponent(0.18).cgColor)
            tileTints[row * 3 + col].setFill()
            path.fill()
            cg.restoreGState()

            NSColor.white.withAlphaComponent(0.55).setStroke()
            path.lineWidth = max(1.0, s * 0.004)
            path.stroke()
        }
    }

    cg.restoreGState()

    // 外圈细腻内高光描边
    NSColor.white.withAlphaComponent(0.28).setStroke()
    bgPath.lineWidth = max(1.0, s * 0.006)
    bgPath.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for (name, size) in sizes {
    let rep = drawIcon(size: size)
    let data = rep.representation(using: .png, properties: [:])!
    try! data.write(to: outputDir.appendingPathComponent(name))
}
