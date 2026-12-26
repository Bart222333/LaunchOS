import AppKit
import CoreImage

/// 全屏模式的不透明壁纸背景：异步读取并降采样模糊桌面壁纸，零主线程卡顿
final class WallpaperBackgroundView: NSView {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    private let fallbackBlurView = NSVisualEffectView()
    private let imageLayer = CALayer()
    private let tintLayer = CALayer()

    private var cachedKey: String?
    private var cachedImage: CGImage?
    private var requestGeneration: Int = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 1.0).cgColor

        fallbackBlurView.material = .hudWindow
        fallbackBlurView.blendingMode = .behindWindow
        fallbackBlurView.state = .active
        fallbackBlurView.appearance = NSAppearance(named: .darkAqua)
        fallbackBlurView.isHidden = true
        addSubview(fallbackBlurView)

        imageLayer.contentsGravity = .resizeAspectFill
        layer?.addSublayer(imageLayer)

        // 深蓝压暗遮罩：保持图标与白色标签在任意壁纸下都有高对比度
        tintLayer.backgroundColor = NSColor(srgbRed: 0.05, green: 0.10, blue: 0.28, alpha: 0.42).cgColor
        layer?.addSublayer(tintLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func syncLayers() {
        fallbackBlurView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        tintLayer.frame = bounds
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        syncLayers()
    }

    /// 重新加载当前激活屏幕的壁纸；blur 为 true 时在后台队列降采样后做高斯模糊
    func refresh(blur: Bool) {
        requestGeneration += 1
        loadAndApply(blur: blur, attempt: 0, generation: requestGeneration)
    }

    private func loadAndApply(blur: Bool, attempt: Int, generation: Int) {
        let screen = LaunchPanel.activeScreen()
        let scale = screen.backingScaleFactor
        let targetMaxDimension = max(screen.frame.width, screen.frame.height) * scale

        var resolvedURL = NSWorkspace.shared.desktopImageURL(for: screen)
        if resolvedURL == nil {
            for s in NSScreen.screens where s != screen {
                resolvedURL = NSWorkspace.shared.desktopImageURL(for: s)
                if resolvedURL != nil { break }
            }
        }

        guard let url = resolvedURL else {
            if attempt < 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    guard let self = self, self.requestGeneration == generation else { return }
                    self.loadAndApply(blur: blur, attempt: attempt + 1, generation: generation)
                }
            } else {
                activateGlassFallback()
            }
            return
        }

        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)|\(mtime)|\(blur)|\(Int(targetMaxDimension))"
        if key == cachedKey, let existing = cachedImage {
            applyImage(existing, scale: scale)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let image = NSImage(contentsOf: url),
                  let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                DispatchQueue.main.async {
                    guard let self = self, self.requestGeneration == generation else { return }
                    if attempt < 2 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                            guard let self = self, self.requestGeneration == generation else { return }
                            self.loadAndApply(blur: blur, attempt: attempt + 1, generation: generation)
                        }
                    } else {
                        self.cachedKey = nil
                        self.cachedImage = nil
                        self.activateGlassFallback()
                    }
                }
                return
            }

            let processed = blur
                ? Self.blurred(cg, maxDimension: min(targetMaxDimension, 1920), radius: 52)
                : Self.downscaled(cg, maxDimension: min(targetMaxDimension, 3840))

            DispatchQueue.main.async {
                guard let self = self, self.requestGeneration == generation else { return }
                self.cachedKey = key
                self.cachedImage = processed
                self.applyImage(processed, scale: scale)
            }
        }
    }

    private func activateGlassFallback() {
        fallbackBlurView.frame = bounds
        fallbackBlurView.isHidden = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        layer?.backgroundColor = NSColor.clear.cgColor
        tintLayer.backgroundColor = NSColor(srgbRed: 0.05, green: 0.10, blue: 0.24, alpha: 0.22).cgColor
        tintLayer.frame = bounds
        CATransaction.commit()
    }

    private func applyImage(_ cg: CGImage?, scale: CGFloat) {
        fallbackBlurView.isHidden = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 1.0).cgColor
        tintLayer.backgroundColor = NSColor(srgbRed: 0.05, green: 0.10, blue: 0.28, alpha: 0.42).cgColor
        imageLayer.contentsScale = scale
        imageLayer.contents = cg
        imageLayer.frame = bounds
        tintLayer.frame = bounds
        CATransaction.commit()
    }

    private static func downscaled(_ cg: CGImage, maxDimension: CGFloat) -> CGImage {
        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        let longest = max(w, h)
        guard longest > maxDimension, maxDimension > 0 else { return cg }
        let ratio = maxDimension / longest
        let ci = CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(scaleX: ratio, y: ratio))
        return ciContext.createCGImage(ci, from: ci.extent) ?? cg
    }

    /// 先降采样再高斯模糊，保证视觉平滑的同时比原图直接模糊快 4~8 倍
    private static func blurred(_ cg: CGImage, maxDimension: CGFloat, radius: CGFloat) -> CGImage? {
        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        let longest = max(w, h)
        let ratio = (longest > maxDimension && maxDimension > 0) ? (maxDimension / longest) : 1.0

        var ci = CIImage(cgImage: cg)
        if ratio < 1.0 {
            ci = ci.transformed(by: CGAffineTransform(scaleX: ratio, y: ratio))
        }
        let scaledRadius = radius * (ci.extent.width / 1920.0)
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return cg }
        filter.setValue(ci.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(max(8, scaledRadius), forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage else { return cg }
        return ciContext.createCGImage(output, from: ci.extent) ?? cg
    }
}
