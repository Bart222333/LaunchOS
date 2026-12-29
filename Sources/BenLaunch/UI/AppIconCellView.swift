import AppKit

/// 单个应用/文件夹图标格子（纯视图 + 统一手动拖拽入口，不再使用系统 NSDraggingSession，
/// 彻底消除子视图抢事件、闪烁与挤跑文件夹问题）
final class AppIconCellView: NSView {
    let item: AppItem

    var onLaunch: ((AppItem) -> Void)?
    var onRevealInFinder: ((AppItem) -> Void)?
    var onAddToDock: ((AppItem) -> Void)?
    var onToggleHidden: ((AppItem) -> Void)?
    var onRenameFolder: ((AppItem) -> Void)?
    var onDissolveFolder: ((AppItem) -> Void)?

    /// 统一手动拖拽生命周期（由 LaunchContainerView 顶层状态机接管）
    var onBeginManualDrag: ((AppIconCellView, NSEvent) -> Void)?
    var onUpdateManualDrag: ((NSEvent) -> Void)?
    var onEndManualDrag: ((NSEvent) -> Void)?

    var isKeyboardSelected = false {
        didSet { updateFocusAppearance(animated: true) }
    }

    private let iconSize: CGFloat
    private let isHiddenApp: Bool
    private let useLightLabel: Bool

    private let iconContainer = NSView()
    private let imageView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let keyboardFocusLayer = CALayer()
    private let mergeHaloLayer = CALayer()

    private var requestedIconBucket: Int = 0
    private var dragStartPoint: NSPoint?
    private var isManualDragging = false
    private var isGhostHidden = false
    private var isMergeHighlighted = false

    var currentIconImage: NSImage? { imageView.image }

    /// 图标区域在窗口坐标系中的 frame（用于起拖与松手飞入动画精准对齐）
    var iconFrameInWindow: NSRect {
        convert(iconContainer.frame, to: nil)
    }

    init(item: AppItem, iconSize: CGFloat, isHiddenApp: Bool, useLightLabel: Bool) {
        self.item = item
        self.iconSize = iconSize
        self.isHiddenApp = isHiddenApp
        self.useLightLabel = useLightLabel
        super.init(frame: .zero)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        wantsLayer = true
        layer?.masksToBounds = false

        keyboardFocusLayer.cornerRadius = 18
        keyboardFocusLayer.cornerCurve = .continuous
        keyboardFocusLayer.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        keyboardFocusLayer.borderWidth = 1.5
        keyboardFocusLayer.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
        keyboardFocusLayer.opacity = 0
        layer?.addSublayer(keyboardFocusLayer)

        mergeHaloLayer.cornerCurve = .continuous
        mergeHaloLayer.backgroundColor = NSColor.white.withAlphaComponent(0.24).cgColor
        mergeHaloLayer.borderWidth = 2.0
        mergeHaloLayer.borderColor = NSColor.white.withAlphaComponent(0.75).cgColor
        mergeHaloLayer.opacity = 0
        layer?.addSublayer(mergeHaloLayer)

        iconContainer.wantsLayer = true
        iconContainer.layer?.masksToBounds = false
        addSubview(iconContainer)

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.alphaValue = isHiddenApp ? 0.48 : 1.0
        iconContainer.addSubview(imageView)

        // 命中内存缓存时同步 0ms 上屏；未命中由 AppGridView 按当前页优先级统一调度加载，
        // 避免一次性为所有不可见页并发发起上百次图标解码堵塞当前页。
        applyCachedIconIfAvailable()

        let displayName = AppNameLocalizer.localizedName(for: item)
        titleLabel.attributedStringValue = AppNameLocalizer.attributedName(displayName)
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.alphaValue = isHiddenApp ? 0.58 : 1.0
        titleLabel.wantsLayer = true
        if useLightLabel {
            titleLabel.textColor = NSColor.white.withAlphaComponent(0.95)
            titleLabel.layer?.shadowColor = NSColor.black.cgColor
            titleLabel.layer?.shadowOpacity = 0.55
            titleLabel.layer?.shadowRadius = 4
            titleLabel.layer?.shadowOffset = CGSize(width: 0, height: -1)
        } else {
            titleLabel.textColor = NSColor.labelColor.withAlphaComponent(0.92)
            titleLabel.layer?.shadowOpacity = 0
        }
        addSubview(titleLabel)
    }

    func setGhostHidden(_ hidden: Bool) {
        guard hidden != isGhostHidden else { return }
        isGhostHidden = hidden
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.12
            iconContainer.animator().alphaValue = hidden ? 0.0 : (isHiddenApp ? 0.48 : 1.0)
            titleLabel.animator().alphaValue = hidden ? 0.0 : (isHiddenApp ? 0.58 : 1.0)
        }
    }

    func setMergeHighlighted(_ highlighted: Bool) {
        guard highlighted != isMergeHighlighted else { return }
        isMergeHighlighted = highlighted
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.16)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0))
        mergeHaloLayer.opacity = highlighted ? 1.0 : 0.0
        if let iconLayer = iconContainer.layer {
            let b = iconContainer.bounds
            let scale: CGFloat = highlighted ? 1.08 : 1.0
            var t = CATransform3DIdentity
            t = CATransform3DTranslate(t, b.midX, b.midY, 0)
            t = CATransform3DScale(t, scale, scale, 1.0)
            t = CATransform3DTranslate(t, -b.midX, -b.midY, 0)
            iconLayer.transform = t
        }
        CATransaction.commit()
    }

    private func applyCachedIconIfAvailable() {
        let bucket = 256
        if item.isFolder {
            if let cached = FolderIconRenderer.cachedImage(items: item.folderItems ?? [], pixelSize: bucket) {
                requestedIconBucket = bucket
                imageView.image = cached
            }
        } else {
            if let cached = AppScanner.shared.cachedIcon(for: item, pixelSize: bucket) {
                requestedIconBucket = bucket
                imageView.image = cached
            }
        }
    }

    /// 由 AppGridView 按「当前页 .veryHigh → 相邻页 .normal → 其余页 .low」调度图标加载
    func ensureIconLoaded(priority: Operation.QueuePriority) {
        let bucket = 256
        if imageView.image != nil && requestedIconBucket == bucket { return }
        requestedIconBucket = bucket

        if item.isFolder {
            let children = item.folderItems ?? []
            if let cached = FolderIconRenderer.cachedImage(items: children, pixelSize: bucket) {
                imageView.image = cached
            } else {
                FolderIconRenderer.loadAsync(items: children, pixelSize: bucket) { [weak self] img in
                    self?.imageView.image = img
                }
            }
        } else {
            if let cached = AppScanner.shared.cachedIcon(for: item, pixelSize: bucket) {
                imageView.image = cached
            } else {
                AppScanner.shared.loadIconAsync(for: item, pixelSize: bucket, priority: priority) { [weak self] img in
                    self?.imageView.image = img
                }
            }
        }
    }

    override func layout() {
        super.layout()
        let b = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        keyboardFocusLayer.frame = b.insetBy(dx: 4, dy: 4)
        CATransaction.commit()

        let maxIcon = min(iconSize, min(b.width - 20, b.height - 34))
        let resolvedIcon = max(36, maxIcon)
        let labelGap: CGFloat = 14
        let totalContentHeight = resolvedIcon + labelGap + 18
        let startY = (b.height - totalContentHeight) / 2

        let labelRect = NSRect(x: 8, y: floor(max(6, startY)), width: floor(max(10, b.width - 16)), height: 18)
        titleLabel.frame = labelRect

        let resolvedInt = floor(resolvedIcon)
        let iconFrame = NSRect(
            x: floor((b.width - resolvedInt) / 2),
            y: floor(labelRect.maxY + labelGap),
            width: resolvedInt,
            height: resolvedInt
        )
        iconContainer.frame = iconFrame
        imageView.frame = iconContainer.bounds

        let scale = window?.backingScaleFactor ?? 2.0
        imageView.layer?.contentsScale = scale

        let haloFrame = iconFrame.insetBy(dx: -10, dy: -10)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mergeHaloLayer.frame = haloFrame
        mergeHaloLayer.cornerRadius = haloFrame.width * 0.26
        mergeHaloLayer.cornerCurve = .continuous
        CATransaction.commit()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard event.buttonNumber == 0 else { return }
        dragStartPoint = event.locationInWindow
        isManualDragging = false
        iconContainer.alphaValue = isHiddenApp ? 0.35 : 0.72
    }

    override func mouseDragged(with event: NSEvent) {
        guard !item.isPathResult, let start = dragStartPoint else { return }
        if !isManualDragging {
            let now = event.locationInWindow
            guard hypot(now.x - start.x, now.y - start.y) > 6 else { return }
            isManualDragging = true
            updateFocusAppearance(animated: false)
            onBeginManualDrag?(self, event)
        } else {
            onUpdateManualDrag?(event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = isManualDragging
        isManualDragging = false
        dragStartPoint = nil
        if wasDragging {
            onEndManualDrag?(event)
            return
        }
        iconContainer.alphaValue = isHiddenApp ? 0.48 : 1.0
        let local = convert(event.locationInWindow, from: nil)
        if bounds.contains(local) {
            onLaunch?(item)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let local = convert(event.locationInWindow, from: nil)
        let iconArea = iconContainer.frame.insetBy(dx: -12, dy: -12)
        let labelArea = titleLabel.frame.insetBy(dx: -8, dy: -6)
        guard iconArea.contains(local) || labelArea.contains(local) else {
            return nil
        }

        let menu = NSMenu()
        let openItem = NSMenuItem(title: item.isFolder ? "打开文件夹" : "打开", action: #selector(handleOpen), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        if item.isFolder {
            let renameItem = NSMenuItem(title: "重命名文件夹", action: #selector(handleRenameFolder), keyEquivalent: "")
            renameItem.target = self
            menu.addItem(renameItem)

            menu.addItem(.separator())

            let dissolveItem = NSMenuItem(title: "解散文件夹（放回主网格）", action: #selector(handleDissolveFolder), keyEquivalent: "")
            dissolveItem.target = self
            menu.addItem(dissolveItem)
        } else {
            let revealItem = NSMenuItem(title: "在访达中显示", action: #selector(handleReveal), keyEquivalent: "")
            revealItem.target = self
            menu.addItem(revealItem)

            if !item.isPathResult {
                let addToDockItem = NSMenuItem(title: "添加到程序坞", action: #selector(handleAddToDock), keyEquivalent: "")
                addToDockItem.target = self
                menu.addItem(addToDockItem)

                menu.addItem(.separator())

                let hideTitle = isHiddenApp ? "取消隐藏" : "隐藏此应用"
                let hideItem = NSMenuItem(title: hideTitle, action: #selector(handleToggleHidden), keyEquivalent: "")
                hideItem.target = self
                menu.addItem(hideItem)
            }
        }

        return menu
    }

    @objc private func handleOpen() { onLaunch?(item) }
    @objc private func handleReveal() { onRevealInFinder?(item) }
    @objc private func handleAddToDock() { onAddToDock?(item) }
    @objc private func handleToggleHidden() { onToggleHidden?(item) }
    @objc private func handleRenameFolder() { onRenameFolder?(item) }
    @objc private func handleDissolveFolder() { onDissolveFolder?(item) }

    private func updateFocusAppearance(animated: Bool) {
        let show = isKeyboardSelected && !isGhostHidden
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.14 : 0.0)
        keyboardFocusLayer.opacity = show ? 1.0 : 0.0
        CATransaction.commit()
    }
}
