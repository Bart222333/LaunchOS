import AppKit

/// 文件夹全屏视图：顶部可悬停点击重命名标题 + 双向平滑缩放玻璃容器 + 拖出容器实时视觉提示
final class FolderOverlayView: NSView, NSTextFieldDelegate {
    let grid = AppGridView()
    var onClose: (() -> Void)?
    /// 文件夹里的图标被拖到容器外：移出文件夹
    var onDropOutside: ((String) -> Void)?
    /// 拖拽停留在容器外超过短暂延迟时自动退出文件夹视图，让主网格接管拖拽并实时挤开其他应用
    var onExitForDragOut: ((String) -> Void)?
    /// 文件夹重命名回调：(folderID, newName)
    var onRenameFolder: ((String, String) -> Void)?

    private let dimLayer = CALayer()
    private let titleField = NSTextField()
    private let titleBackdrop = CALayer()
    /// 直接复用底层 WallpaperBackgroundView 已缓存的桌面模糊背景，
    /// 不再用 .behindWindow 额外重做一次实时模糊，杜绝灰白发雾与 GPU 重复渲染开销
    private let container = NSView()
    private let dragOutHintLabel = NSTextField(labelWithString: "松手移出文件夹")
    private var titleTrackingArea: NSTrackingArea?
    private var isTitleHovered = false
    private var isDraggingOutside = false
    private var dragOutTimer: Timer?
    private var pendingDragOutAppID: String?
    private var folder: AppItem? = nil
    private var pendingCloseOnMouseUp = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        build()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func build() {
        dimLayer.backgroundColor = NSColor.black.withAlphaComponent(0.18).cgColor
        dimLayer.opacity = 0
        layer?.addSublayer(dimLayer)

        titleBackdrop.cornerRadius = 11
        titleBackdrop.cornerCurve = .continuous
        titleBackdrop.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        titleBackdrop.borderWidth = 1
        titleBackdrop.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        titleBackdrop.opacity = 0
        layer?.addSublayer(titleBackdrop)

        titleField.stringValue = ""
        titleField.placeholderString = "文件夹名称"
        titleField.font = NSFont.systemFont(ofSize: 21, weight: .semibold)
        titleField.textColor = .white
        titleField.alignment = .center
        titleField.isBordered = false
        titleField.drawsBackground = false
        titleField.focusRingType = .none
        titleField.isEditable = true
        titleField.isSelectable = true
        titleField.delegate = self
        titleField.toolTip = "点击重命名文件夹"
        addSubview(titleField)

        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(srgbRed: 0.14, green: 0.18, blue: 0.26, alpha: 0.46).cgColor
        container.layer?.cornerRadius = 30
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        addSubview(container)

        grid.allowsMerge = false
        container.addSubview(grid)

        dragOutHintLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        dragOutHintLabel.textColor = NSColor.white.withAlphaComponent(0.82)
        dragOutHintLabel.alignment = .center
        dragOutHintLabel.alphaValue = 0
        addSubview(dragOutHintLabel)

        registerForDraggedTypes([AppDrag.appIDType, .string])
        isHidden = true
    }

    private func setDragOutsideFeedback(_ outside: Bool, appID: String? = nil) {
        if !outside {
            dragOutTimer?.invalidate()
            dragOutTimer = nil
            pendingDragOutAppID = nil
        } else if let appID, pendingDragOutAppID != appID || dragOutTimer == nil {
            pendingDragOutAppID = appID
            dragOutTimer?.invalidate()
            dragOutTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
                guard let self = self, self.isDraggingOutside, let id = self.pendingDragOutAppID else { return }
                self.dragOutTimer = nil
                self.pendingDragOutAppID = nil
                self.onExitForDragOut?(id)
            }
        }
        guard outside != isDraggingOutside else { return }
        isDraggingOutside = outside

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
            dragOutHintLabel.animator().alphaValue = outside ? 1.0 : 0.0
        }

        if let cLayer = container.layer {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.16)
            cLayer.borderColor = outside
                ? NSColor.white.withAlphaComponent(0.38).cgColor
                : NSColor.white.withAlphaComponent(0.18).cgColor
            let targetScale: CGFloat = outside ? 0.982 : 1.0
            let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
            scaleAnim.fromValue = cLayer.presentation()?.value(forKeyPath: "transform.scale") ?? 1.0
            scaleAnim.toValue = targetScale
            scaleAnim.duration = 0.16
            scaleAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            cLayer.transform = CATransform3DMakeScale(targetScale, targetScale, 1.0)
            cLayer.add(scaleAnim, forKey: "dragOutScale")
            CATransaction.commit()
        }
    }

    /// 文件夹玻璃容器在窗口坐标系中的区域（用于统一手动拖拽判断是否拖出文件夹）
    var containerFrameInWindow: NSRect {
        convert(container.frame, to: nil)
    }

    func updateDragOutsideHint(_ outside: Bool) {
        setDragOutsideFeedback(outside)
    }

    func present(_ folder: AppItem, animated: Bool = true) {
        let wasHidden = isHidden
        self.folder = folder
        titleField.stringValue = folder.name
        setTitleBackdropState(editing: false)
        grid.update(
            items: folder.folderItems ?? [],
            hiddenIDs: [],
            columns: 7,
            rows: 3,
            iconSize: 76,
            useLightLabel: true,
            resetPage: wasHidden
        )
        isHidden = false
        alphaValue = 1.0
        needsLayout = true
        layoutSubtreeIfNeeded()

        if animated && wasHidden, let cLayer = container.layer {
            let b = container.frame
            cLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            cLayer.position = CGPoint(x: b.midX, y: b.midY)

            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.92
            scale.toValue = 1.0
            scale.duration = 0.24
            scale.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 1.0, 0.32, 1.0)
            cLayer.transform = CATransform3DIdentity
            cLayer.add(scale, forKey: "folderOpenScale")

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0
            fade.duration = 0.18
            cLayer.opacity = 1.0
            cLayer.add(fade, forKey: "folderOpenFade")

            CATransaction.begin()
            CATransaction.setAnimationDuration(0.20)
            dimLayer.opacity = 1.0
            CATransaction.commit()
        } else {
            dimLayer.opacity = 1.0
            container.layer?.transform = CATransform3DIdentity
            container.layer?.opacity = 1.0
        }
    }

    func dismiss(animated: Bool = true, completion: (() -> Void)? = nil) {
        guard !isHidden else {
            completion?()
            return
        }
        if isEditingTitle {
            window?.makeFirstResponder(nil)
        }
        setDragOutsideFeedback(false)

        guard animated, let cLayer = container.layer else {
            isHidden = true
            dimLayer.opacity = 0
            completion?()
            return
        }

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.0
        scale.toValue = 0.93
        scale.duration = 0.16
        scale.timingFunction = CAMediaTimingFunction(name: .easeIn)
        cLayer.add(scale, forKey: "folderCloseScale")

        CATransaction.begin()
        CATransaction.setAnimationDuration(0.16)
        dimLayer.opacity = 0
        CATransaction.commit()

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
            self.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            self.isHidden = true
            self.alphaValue = 1.0
            self.container.layer?.transform = CATransform3DIdentity
            completion?()
        })
    }

    func beginRenaming() {
        window?.makeFirstResponder(titleField)
        titleField.currentEditor()?.selectAll(nil)
        setTitleBackdropState(editing: true)
    }

    var isEditingTitle: Bool {
        window?.firstResponder === titleField.currentEditor()
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        setTitleBackdropState(editing: true)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        setTitleBackdropState(editing: false)
        commitRename()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            titleField.stringValue = folder?.name ?? ""
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }

    private func commitRename() {
        guard let folder = folder else { return }
        let trimmed = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            titleField.stringValue = folder.name
            return
        }
        guard trimmed != folder.name else { return }
        onRenameFolder?(folder.id, trimmed)
    }

    private func setTitleBackdropState(editing: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.14)
        if editing {
            titleBackdrop.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
            titleBackdrop.borderColor = NSColor.white.withAlphaComponent(0.34).cgColor
            titleBackdrop.opacity = 1.0
        } else if isTitleHovered {
            titleBackdrop.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            titleBackdrop.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            titleBackdrop.opacity = 1.0
        } else {
            titleBackdrop.opacity = 0.0
        }
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = titleTrackingArea {
            removeTrackingArea(existing)
        }
        let rect = titleField.frame.insetBy(dx: -12, dy: -6)
        let area = NSTrackingArea(
            rect: rect,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        titleTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isTitleHovered = true
        if !isEditingTitle {
            setTitleBackdropState(editing: false)
        }
    }

    override func mouseExited(with event: NSEvent) {
        isTitleHovered = false
        if !isEditingTitle {
            setTitleBackdropState(editing: false)
        }
    }

    override func layout() {
        super.layout()
        let b = bounds
        guard b.width > 1, b.height > 1 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.frame = b
        CATransaction.commit()

        let cw = min(max(360, b.width - 80), 1560)
        let ch = min(460, max(220, b.height - 130))
        let cy = max(44, (b.height - ch) / 2 - 16)
        container.frame = NSRect(x: (b.width - cw) / 2, y: cy, width: cw, height: ch)
        if let cLayer = container.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            cLayer.position = CGPoint(x: container.frame.midX, y: container.frame.midY)
            CATransaction.commit()
        }

        let titleW: CGFloat = min(320, cw - 40)
        let titleH: CGFloat = 32
        let titleY = min(b.height - 40, cy + ch + 18)
        let titleRect = NSRect(x: (b.width - titleW) / 2, y: titleY, width: titleW, height: titleH)
        titleField.frame = titleRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        titleBackdrop.frame = titleRect.insetBy(dx: -10, dy: -3)
        CATransaction.commit()

        dragOutHintLabel.frame = NSRect(x: 0, y: max(12, cy - 32), width: b.width, height: 20)
        grid.frame = container.bounds.insetBy(dx: 28, dy: 22)
        updateTrackingAreas()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        pendingCloseOnMouseUp = false
        let local = convert(event.locationInWindow, from: nil)
        if titleField.frame.insetBy(dx: -10, dy: -4).contains(local) {
            beginRenaming()
            return
        }
        if isEditingTitle {
            window?.makeFirstResponder(nil)
            return
        }
        if !container.frame.contains(local) {
            // 在 mouseUp 时才真正关闭文件夹并露出底层网格，
            // 彻底阻止按下/松开事件穿透到底层主网格误打开应用
            pendingCloseOnMouseUp = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        // 拦截拖拽事件，避免穿透到底层主网格触发翻页
    }

    override func mouseUp(with event: NSEvent) {
        guard pendingCloseOnMouseUp else { return }
        pendingCloseOnMouseUp = false
        let local = convert(event.locationInWindow, from: nil)
        if !container.frame.contains(local) {
            onClose?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        // 拦截右键事件，避免穿透到底层主网格
    }

    override func scrollWheel(with event: NSEvent) {
        // 拦截滚轮/触控板滑动，避免文件夹打开时误翻底层主网格页面
    }
}
