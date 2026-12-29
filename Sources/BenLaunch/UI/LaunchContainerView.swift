import AppKit

/// 启动台主容器视图 —— UI 对齐参考 LaunchOS 2.5.1：
/// - 全屏模式：无面板遮罩，直接透出桌面壁纸；菜单栏自动隐藏，程序坞悬浮于上层
/// - 窗口模式：深色毛玻璃圆角悬浮窗
/// - 顶部深色胶囊搜索栏：放大镜 + 「搜索应用」占位符 + 右端 ••• 主菜单按钮
/// - 底部简洁页码圆点（当前页白色大点，其余半透明小点），无玻璃药丸容器、无两侧箭头
final class LaunchContainerView: NSView, NSTextFieldDelegate, NSDraggingSource {
    var onSearchChanged: ((String) -> Void)?
    var onSearchSubmit: (() -> Void)?
    /// ••• 按钮点击：参数为按钮在面板内容坐标系中的锚点矩形（用于弹出主菜单）
    var onOpenMainMenu: ((NSRect) -> Void)?
    var onEmptyBackgroundClick: (() -> Void)?
    /// 右键空白处构建主菜单（由 AppDelegate 提供）
    var buildMainMenu: (() -> NSMenu?)?
    /// 拖拽取消或交接给系统拖放（如 Dock）时的清理回调
    var onDragCancelledOrHandedOff: (() -> Void)?

    let gridView = AppGridView()
    let searchField = NSTextField()
    let folderOverlay = FolderOverlayView()
    private var isFolderMode = false

    // 全屏模式：不透明壁纸背景（盖住其他窗口，对齐参考）
    private let wallpaperView = WallpaperBackgroundView()
    // 窗口模式深色毛玻璃背景
    private let windowBackground = NSVisualEffectView()
    private let backgroundBorderLayer = CALayer()

    // 搜索胶囊（深色半透明 + 细描边）
    private let searchCapsule = NSVisualEffectView()
    private let capsuleTintLayer = CALayer()
    private let searchIcon = NSImageView()
    private let clearButton = FirstClickButton()
    private let menuButton = FirstClickButton()
    private let pathFeedbackLabel = NSTextField(labelWithString: "")
    private var pathFeedbackHideWorkItem: DispatchWorkItem?
    private var isPathSearchActive = false

    private var pageDots: [NSButton] = []
    private var isFullScreenMode = false
    private var lastBlurWallpaper = true

    // 统一手动拖拽浮空状态机（覆盖主网格与文件夹，零系统拖拽冲突；拖入 Dock 区时无缝交接系统拖放）
    private struct ActiveManualDrag {
        let dragID: String
        let isFolder: Bool
        let itemURL: URL
        let iconImage: NSImage?
        weak var sourceCell: AppIconCellView?
        let grabOffset: NSPoint
        let baseSize: NSSize
        var startedInFolder: Bool
        var hasExitedFolder: Bool
    }
    private let floatingDragView = NSImageView()
    private var manualDrag: ActiveManualDrag?
    private var dragEventMonitor: Any?

    /// 搜索胶囊高度：对齐参考 LaunchOS（约 40pt）
    private let capsuleHeight: CGFloat = 40

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        wantsLayer = true
        layer?.masksToBounds = false

        // 全屏模式壁纸背景（最底层）
        addSubview(wallpaperView)

        // 窗口模式背景（固定深色毛玻璃外观，确保浅色系统下白色文字依然清晰可读）
        windowBackground.material = .hudWindow
        windowBackground.blendingMode = .behindWindow
        windowBackground.state = .active
        windowBackground.appearance = NSAppearance(named: .darkAqua)
        windowBackground.wantsLayer = true
        windowBackground.layer?.cornerRadius = 26
        windowBackground.layer?.cornerCurve = .continuous
        windowBackground.layer?.masksToBounds = true
        backgroundBorderLayer.cornerRadius = 26
        backgroundBorderLayer.cornerCurve = .continuous
        backgroundBorderLayer.borderWidth = 1
        backgroundBorderLayer.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        windowBackground.layer?.addSublayer(backgroundBorderLayer)
        addSubview(windowBackground)

        // 主网格
        gridView.onEmptyBackgroundClick = { [weak self] in
            self?.onEmptyBackgroundClick?()
        }
        addSubview(gridView)

        // 搜索胶囊（纯视觉底层；控件全部挂在容器上，避免 NSVisualEffectView 拦截子视图事件）
        searchCapsule.material = .hudWindow
        searchCapsule.blendingMode = .behindWindow
        searchCapsule.state = .active
        searchCapsule.wantsLayer = true
        searchCapsule.layer?.cornerRadius = capsuleHeight / 2
        searchCapsule.layer?.cornerCurve = .continuous
        searchCapsule.layer?.masksToBounds = true
        capsuleTintLayer.cornerRadius = capsuleHeight / 2
        capsuleTintLayer.cornerCurve = .continuous
        capsuleTintLayer.backgroundColor = NSColor.black.withAlphaComponent(0.30).cgColor
        capsuleTintLayer.borderWidth = 1
        capsuleTintLayer.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        addSubview(searchCapsule)
        searchCapsule.layer?.addSublayer(capsuleTintLayer)

        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "搜索")?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        searchIcon.imageScaling = .scaleProportionallyDown
        searchIcon.contentTintColor = NSColor.white.withAlphaComponent(0.72)
        addSubview(searchIcon)

        searchField.cell = VerticallyCenteredTextFieldCell()
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.isEditable = true
        searchField.isSelectable = true
        searchField.usesSingleLineMode = true
        searchField.lineBreakMode = .byTruncatingTail
        searchField.font = NSFont.systemFont(ofSize: 14, weight: .regular)
        searchField.textColor = .white
        searchField.delegate = self
        addSubview(searchField)

        clearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "清除搜索")
        clearButton.isBordered = false
        clearButton.contentTintColor = NSColor.white.withAlphaComponent(0.55)
        clearButton.target = self
        clearButton.action = #selector(handleClearSearch)
        clearButton.isHidden = true
        addSubview(clearButton)

        menuButton.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "主菜单")?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
        menuButton.isBordered = false
        menuButton.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        menuButton.toolTip = "主菜单"
        menuButton.target = self
        menuButton.action = #selector(handleMenuButton)
        addSubview(menuButton)

        pathFeedbackLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        pathFeedbackLabel.textColor = NSColor(calibratedRed: 1.0, green: 0.56, blue: 0.52, alpha: 0.96)
        pathFeedbackLabel.alignment = .center
        pathFeedbackLabel.wantsLayer = true
        pathFeedbackLabel.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
        pathFeedbackLabel.layer?.cornerRadius = 10
        pathFeedbackLabel.layer?.cornerCurve = .continuous
        pathFeedbackLabel.layer?.masksToBounds = true
        pathFeedbackLabel.isHidden = true
        addSubview(pathFeedbackLabel)

        // 文件夹全屏视图放在主网格与搜索栏之上，彻底遮挡并拦截底层点击事件（默认隐藏）
        addSubview(folderOverlay)

        applyAppearance(isFullScreen: false)
        setupUnifiedManualDrag()
    }

    private func setupUnifiedManualDrag() {
        floatingDragView.imageScaling = .scaleProportionallyUpOrDown
        floatingDragView.wantsLayer = true
        floatingDragView.layer?.shadowColor = NSColor.black.cgColor
        floatingDragView.layer?.shadowOpacity = 0.42
        floatingDragView.layer?.shadowRadius = 16
        floatingDragView.layer?.shadowOffset = CGSize(width: 0, height: -8)
        floatingDragView.isHidden = true
        addSubview(floatingDragView)

        gridView.onBeginCellDrag = { [weak self] cell, event in
            self?.beginManualDrag(from: cell, event: event, inFolder: false)
        }
        gridView.onUpdateCellDrag = { [weak self] event in
            self?.updateManualDrag(event: event)
        }
        gridView.onEndCellDrag = { [weak self] event in
            self?.endManualDrag(event: event)
        }

        folderOverlay.grid.onBeginCellDrag = { [weak self] cell, event in
            self?.beginManualDrag(from: cell, event: event, inFolder: true)
        }
        folderOverlay.grid.onUpdateCellDrag = { [weak self] event in
            self?.updateManualDrag(event: event)
        }
        folderOverlay.grid.onEndCellDrag = { [weak self] event in
            self?.endManualDrag(event: event)
        }
    }

    private func beginManualDrag(from cell: AppIconCellView, event: NSEvent, inFolder: Bool) {
        cancelManualDrag()
        let iconWinRect = cell.iconFrameInWindow
        let winPt = event.locationInWindow
        let grabOffset = NSPoint(x: winPt.x - iconWinRect.midX, y: winPt.y - iconWinRect.midY)

        manualDrag = ActiveManualDrag(
            dragID: cell.item.id,
            isFolder: cell.item.isFolder,
            itemURL: cell.item.url,
            iconImage: cell.currentIconImage,
            sourceCell: cell,
            grabOffset: grabOffset,
            baseSize: iconWinRect.size,
            startedInFolder: inFolder,
            hasExitedFolder: false
        )

        cell.setGhostHidden(true)

        let localRect = convert(iconWinRect, from: nil)
        let liftedSize = NSSize(width: localRect.width * 1.12, height: localRect.height * 1.12)
        floatingDragView.image = cell.currentIconImage
        floatingDragView.alphaValue = 1.0
        floatingDragView.frame = NSRect(
            x: localRect.midX - liftedSize.width / 2,
            y: localRect.midY - liftedSize.height / 2,
            width: liftedSize.width,
            height: liftedSize.height
        )
        // 确保浮空图标始终处于最顶层（高于主网格、文件夹遮罩、搜索栏）
        floatingDragView.removeFromSuperview()
        addSubview(floatingDragView)
        floatingDragView.isHidden = false

        if let fLayer = floatingDragView.layer {
            let pop = CABasicAnimation(keyPath: "transform.scale")
            pop.fromValue = 0.89
            pop.toValue = 1.0
            pop.duration = 0.14
            pop.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            fLayer.add(pop, forKey: "dragLift")
        }

        // 用窗口级 local monitor 接管拖拽全生命周期：
        // 即使从文件夹拖出时 folderOverlay 被隐藏或 cell 被重建，也绝不会丢失 mouseDragged / mouseUp 导致卡死
        dragEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] ev in
            guard let self = self, self.manualDrag != nil else { return ev }
            switch ev.type {
            case .leftMouseDragged:
                self.updateManualDrag(event: ev)
                return nil
            case .leftMouseUp:
                self.endManualDrag(event: ev)
                return ev
            case .keyDown where ev.keyCode == 53: // Esc 取消拖拽
                self.cancelManualDrag()
                return nil
            default:
                return ev
            }
        }
    }

    private func removeDragEventMonitor() {
        if let monitor = dragEventMonitor {
            NSEvent.removeMonitor(monitor)
            dragEventMonitor = nil
        }
    }

    func cancelManualDrag() {
        removeDragEventMonitor()
        guard let drag = manualDrag else { return }
        manualDrag = nil
        gridView.cancelManualDrag()
        folderOverlay.grid.cancelManualDrag()
        folderOverlay.updateDragOutsideHint(false)
        floatingDragView.isHidden = true
        floatingDragView.image = nil
        drag.sourceCell?.setGhostHidden(false)
        onDragCancelledOrHandedOff?()
    }

    deinit {
        removeDragEventMonitor()
    }

    // MARK: - 外部系统拖放交接（拖到程序坞 / 桌面）

    private func shouldHandoffToSystemDrag(winPoint: NSPoint) -> Bool {
        guard let win = window, let screen = win.screen else { return false }
        let localPt = convert(winPoint, from: nil)
        if !isFullScreenMode {
            // 窗口模式：拖出窗口外 8pt 即交接给系统拖放（可拖到 Dock 或桌面）
            return !bounds.insetBy(dx: -8, dy: -8).contains(localPt)
        }
        // 全屏模式：进入 Dock 所在屏幕边缘区域时交接给系统拖放
        let screenPt = win.convertPoint(toScreen: winPoint)
        let sf = screen.frame
        let vf = screen.visibleFrame
        let bottomDock = vf.minY - sf.minY
        let leftDock = vf.minX - sf.minX
        let rightDock = sf.maxX - vf.maxX

        if leftDock > 24 && screenPt.x <= sf.minX + leftDock + 10 {
            return true
        }
        if rightDock > 24 && screenPt.x >= sf.maxX - rightDock - 10 {
            return true
        }
        // 默认/自动隐藏 Dock 位于底部：主网格底边在 y=122，低于 y=86（或高于实际 Dock 顶边 10pt）时触发交接
        let bottomTrigger = max(86, bottomDock + 10)
        return screenPt.y <= sf.minY + bottomTrigger
    }

    private func handoffDragToSystem(_ drag: ActiveManualDrag, event: NSEvent) {
        guard FileManager.default.fileExists(atPath: drag.itemURL.path) else { return }
        let currentFrame = floatingDragView.frame
        let image = drag.iconImage ?? NSWorkspace.shared.icon(forFile: drag.itemURL.path)

        // 清理内部拖拽状态与监听器，防止与系统 NSDraggingSession 抢事件
        cancelManualDrag()

        let draggingItem = NSDraggingItem(pasteboardWriter: drag.itemURL as NSURL)
        draggingItem.setDraggingFrame(currentFrame, contents: image)
        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : []
    }

    private func updateManualDrag(event: NSEvent) {
        guard var drag = manualDrag else { return }
        let winPt = event.locationInWindow
        let centerWin = NSPoint(x: winPt.x - drag.grabOffset.x, y: winPt.y - drag.grabOffset.y)
        let centerLocal = convert(centerWin, from: nil)
        let w = floatingDragView.frame.width
        let h = floatingDragView.frame.height
        floatingDragView.frame = NSRect(x: centerLocal.x - w / 2, y: centerLocal.y - h / 2, width: w, height: h)

        // 普通应用图标拖入屏幕 Dock 区域（或窗口模式下拖出窗口边界）时，无缝交接给系统 NSDraggingSession，
        // 让程序坞像原生 Launchpad 一样自动张开空位接收固定。
        if !drag.isFolder && shouldHandoffToSystemDrag(winPoint: winPt) {
            handoffDragToSystem(drag, event: event)
            return
        }

        if drag.startedInFolder && !drag.hasExitedFolder {
            let expanded = folderOverlay.containerFrameInWindow.insetBy(dx: -16, dy: -16)
            if expanded.contains(winPt) {
                folderOverlay.updateDragOutsideHint(false)
                folderOverlay.grid.updateManualDrag(dragID: drag.dragID, isFolder: drag.isFolder, windowPoint: centerWin)
            } else {
                // 拖出文件夹容器外：立即淡出文件夹露出主网格，同一个浮空图标无缝交给主网格接管
                drag.hasExitedFolder = true
                manualDrag = drag
                folderOverlay.updateDragOutsideHint(false)
                folderOverlay.grid.cancelManualDrag()
                folderOverlay.onExitForDragOut?(drag.dragID)
                gridView.updateManualDrag(dragID: drag.dragID, isFolder: drag.isFolder, windowPoint: centerWin)
            }
            return
        }

        gridView.updateManualDrag(dragID: drag.dragID, isFolder: drag.isFolder, windowPoint: centerWin)
    }

    private func endManualDrag(event: NSEvent) {
        removeDragEventMonitor()
        guard let drag = manualDrag else { return }
        manualDrag = nil

        let winPt = event.locationInWindow
        let centerWin = NSPoint(x: winPt.x - drag.grabOffset.x, y: winPt.y - drag.grabOffset.y)

        let targetGrid = (drag.startedInFolder && !drag.hasExitedFolder) ? folderOverlay.grid : gridView
        let (destWinRect, gridCommit) = targetGrid.finishManualDrag(
            dragID: drag.dragID,
            isFolder: drag.isFolder,
            windowPoint: centerWin
        )

        // 若从文件夹拖出后松手在主网格有效槽位之外，兜底把该应用移出文件夹放回主网格
        let commit: () -> Void
        if drag.startedInFolder && drag.hasExitedFolder && destWinRect == nil {
            commit = { [weak self] in
                self?.folderOverlay.onDropOutside?(drag.dragID)
            }
        } else {
            commit = gridCommit
        }

        let finalLocalRect: NSRect
        if let destWinRect {
            finalLocalRect = convert(destWinRect, from: nil)
        } else if let src = drag.sourceCell {
            finalLocalRect = convert(src.iconFrameInWindow, from: nil)
        } else {
            finalLocalRect = floatingDragView.frame
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            floatingDragView.animator().frame = finalLocalRect
        }, completionHandler: { [weak self] in
            self?.floatingDragView.isHidden = true
            self?.floatingDragView.image = nil
            drag.sourceCell?.setGhostHidden(false)
            commit()
        })
    }

    /// 进入文件夹视图：隐藏搜索栏控件与页码圆点，主网格柔和缩放退隐，平滑展开文件夹玻璃容器
    func enterFolderMode(_ folder: AppItem, animated: Bool = true) {
        let wasFolderMode = isFolderMode
        isFolderMode = true
        searchCapsule.isHidden = true
        searchIcon.isHidden = true
        searchField.isHidden = true
        clearButton.isHidden = true
        menuButton.isHidden = true
        pathFeedbackLabel.isHidden = true
        pageDots.forEach { $0.isHidden = true }

        if animated && !wasFolderMode {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                gridView.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                guard let self = self, self.isFolderMode else { return }
                self.gridView.isHidden = true
                self.gridView.alphaValue = 1.0
            })
        } else {
            gridView.isHidden = true
            gridView.alphaValue = 1.0
        }

        folderOverlay.present(folder, animated: animated)
        needsLayout = true
    }

    func exitFolderMode(animated: Bool = true) {
        guard isFolderMode else { return }
        isFolderMode = false

        // 立刻露出主网格与顶部搜索栏（与文件夹淡出并发进行），
        // 保证从文件夹拖出图标的瞬间即可看到主网格并实时挤位
        searchCapsule.isHidden = false
        searchIcon.isHidden = false
        searchField.isHidden = false
        clearButton.isHidden = searchField.stringValue.isEmpty
        menuButton.isHidden = false
        pageDots.forEach { $0.isHidden = false }
        gridView.isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()

        if animated {
            gridView.alphaValue = 0.0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                self.gridView.animator().alphaValue = 1.0
            }
        } else {
            gridView.alphaValue = 1.0
        }

        folderOverlay.dismiss(animated: animated, completion: nil)
    }

    func applyAppearance(isFullScreen: Bool, blurWallpaper: Bool = true) {
        isFullScreenMode = isFullScreen
        lastBlurWallpaper = blurWallpaper
        wallpaperView.isHidden = !isFullScreen
        // 全屏只混合当前壁纸，避免透出桌面上其他窗口的颜色。
        searchCapsule.blendingMode = isFullScreen ? .withinWindow : .behindWindow
        searchCapsule.material = isFullScreen ? .headerView : .hudWindow
        searchCapsule.appearance = isFullScreen ? NSAppearance(named: .darkAqua) : nil
        capsuleTintLayer.backgroundColor = NSColor.black.withAlphaComponent(isFullScreen ? 0.06 : 0.30).cgColor
        capsuleTintLayer.borderWidth = isFullScreen ? 0.5 : 1
        capsuleTintLayer.borderColor = NSColor.white.withAlphaComponent(isFullScreen ? 0.28 : 0.20).cgColor
        if isFullScreen {
            wallpaperView.refresh(blur: blurWallpaper)
        }
        windowBackground.isHidden = isFullScreen
        updatePlaceholder()
        applyDotAppearance()
        needsLayout = true
    }

    private func updatePlaceholder() {
        searchField.placeholderAttributedString = NSAttributedString(
            string: "搜索应用",
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.55),
                .font: NSFont.systemFont(ofSize: 14, weight: .regular)
            ]
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance(isFullScreen: isFullScreenMode, blurWallpaper: lastBlurWallpaper)
    }

    override func layout() {
        super.layout()
        let b = bounds
        guard b.width > 1, b.height > 1 else { return }

        if isFullScreenMode {
            wallpaperView.frame = b
            wallpaperView.syncLayers()
        } else {
            windowBackground.frame = b
            backgroundBorderLayer.frame = b.insetBy(dx: 0.5, dy: 0.5)
        }

        folderOverlay.frame = b
        if isFolderMode { return }

        // 顶部搜索胶囊（对齐参考：窄胶囊、居中、贴近顶部；粘贴本地路径时自动加宽便于完整查看）
        let searchW: CGFloat
        if isPathSearchActive {
            searchW = floor(isFullScreenMode
                ? min(580, max(420, b.width * 0.36))
                : min(b.width - 80, 480))
        } else {
            searchW = floor(isFullScreenMode
                ? min(320, max(224, b.width * 0.125))
                : min(b.width - 120, 300))
        }
        let topMargin: CGFloat = isFullScreenMode ? 46 : 18
        searchCapsule.frame = NSRect(
            x: floor((b.width - searchW) / 2),
            y: floor(b.height - topMargin - capsuleHeight),
            width: searchW,
            height: capsuleHeight
        )
        capsuleTintLayer.frame = searchCapsule.bounds

        if !pathFeedbackLabel.isHidden {
            let fit = pathFeedbackLabel.sizeThatFits(NSSize(width: searchW, height: 24))
            let pillW = floor(min(searchW, max(120, fit.width + 24)))
            let pillH: CGFloat = 22
            pathFeedbackLabel.frame = NSRect(
                x: floor((b.width - pillW) / 2),
                y: searchCapsule.frame.minY - pillH - 6,
                width: pillW,
                height: pillH
            )
        }

        // 搜索胶囊内控件（偶数尺寸 + 垂直居中单元格，保证放大镜 / 文本 / ••• 严格在同一条水平中线上）
        let cap = searchCapsule.frame
        let iconSize: CGFloat = 16
        searchIcon.frame = NSRect(
            x: cap.minX + 13,
            y: floor(cap.minY + (capsuleHeight - iconSize) / 2),
            width: iconSize,
            height: iconSize
        )

        let menuW: CGFloat = 18
        menuButton.frame = NSRect(
            x: cap.maxX - menuW - 11,
            y: floor(cap.minY + (capsuleHeight - menuW) / 2),
            width: menuW,
            height: menuW
        )

        let clearW: CGFloat = 16
        clearButton.frame = NSRect(
            x: menuButton.frame.minX - clearW - 6,
            y: floor(cap.minY + (capsuleHeight - clearW) / 2),
            width: clearW,
            height: clearW
        )

        let fieldLeft = cap.minX + 36
        let fieldRight = (clearButton.isHidden ? menuButton.frame.minX : clearButton.frame.minX) - 6
        searchField.frame = NSRect(
            x: fieldLeft,
            y: cap.minY,
            width: max(40, fieldRight - fieldLeft),
            height: capsuleHeight
        )

        // 主网格（对齐参考：左右留白更宽，底部为页码点与程序坞留出空间）
        // 网格左右各有 12 pt 内边距，七列时每列占屏宽的 1/8。
        let sideMargin: CGFloat = isFullScreenMode ? max(0, b.width / 16 - 12) : 36
        let gridTop = searchCapsule.frame.minY - (isFullScreenMode ? 25 : 14)
        let gridBottom: CGFloat = isFullScreenMode ? 122 : 44
        gridView.frame = NSRect(
            x: sideMargin,
            y: gridBottom,
            width: max(200, b.width - sideMargin * 2),
            height: max(120, gridTop - gridBottom)
        )

        layoutPageDots()
    }

    // MARK: - 页码圆点（简洁样式，无容器）

    func updatePageDots(current: Int, total: Int) {
        pageDots.forEach { $0.removeFromSuperview() }
        pageDots.removeAll()
        guard total > 1 else {
            needsLayout = true
            return
        }
        for idx in 0..<total {
            let dot = FirstClickButton()
            dot.title = ""
            dot.isBordered = false
            dot.wantsLayer = true
            dot.isHidden = isFolderMode
            dot.tag = idx
            dot.target = self
            dot.action = #selector(handleDotClick(_:))
            addSubview(dot)
            pageDots.append(dot)
        }
        applyDotAppearance()
        needsLayout = true
    }

    private func applyDotAppearance() {
        for (idx, dot) in pageDots.enumerated() {
            let active = idx == gridView.currentPage
            dot.layer?.cornerRadius = active ? 4 : 3
            dot.layer?.cornerCurve = .continuous
            dot.layer?.backgroundColor = NSColor.white.withAlphaComponent(active ? 0.95 : 0.32).cgColor
        }
    }

    private func layoutPageDots() {
        let count = pageDots.count
        guard count > 0 else { return }
        let activeSize: CGFloat = 8
        let normalSize: CGFloat = 6
        let spacing: CGFloat = 13
        let totalW = CGFloat(count - 1) * ((activeSize + normalSize) / 2 + spacing) + activeSize
        let y: CGFloat = isFullScreenMode ? 96 : 16
        var x = (bounds.width - totalW) / 2
        for (idx, dot) in pageDots.enumerated() {
            let s = idx == gridView.currentPage ? activeSize : normalSize
            dot.frame = NSRect(x: x, y: y, width: s, height: s)
            x += s + spacing
        }
    }

    // MARK: - 搜索交互

    func setPathSearchActive(_ active: Bool) {
        guard active != isPathSearchActive else { return }
        isPathSearchActive = active
        clearPathFeedback()
        let symbolName = active ? "folder" : "magnifyingglass"
        let desc = active ? "定位路径" : "搜索"
        searchIcon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: desc)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        searchIcon.contentTintColor = active
            ? NSColor(calibratedRed: 0.56, green: 0.84, blue: 0.72, alpha: 0.96)
            : NSColor.white.withAlphaComponent(0.72)
        if active {
            capsuleTintLayer.borderWidth = 1
            capsuleTintLayer.borderColor = NSColor(calibratedRed: 0.33, green: 0.65, blue: 0.53, alpha: 0.78).cgColor
        } else {
            capsuleTintLayer.borderWidth = isFullScreenMode ? 0.5 : 1
            capsuleTintLayer.borderColor = NSColor.white.withAlphaComponent(isFullScreenMode ? 0.28 : 0.20).cgColor
        }
        needsLayout = true
    }

    func showPathNotFoundFeedback(_ message: String) {
        pathFeedbackHideWorkItem?.cancel()
        pathFeedbackLabel.stringValue = message
        pathFeedbackLabel.isHidden = false
        capsuleTintLayer.borderWidth = 1
        capsuleTintLayer.borderColor = NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.38, alpha: 0.82).cgColor
        needsLayout = true
        layoutSubtreeIfNeeded()

        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let shake = CAKeyframeAnimation(keyPath: "position.x")
            let baseX = searchCapsule.layer?.position.x ?? searchCapsule.frame.origin.x
            shake.values = [baseX, baseX - 7, baseX + 7, baseX - 4, baseX + 4, baseX]
            shake.keyTimes = [0, 0.2, 0.4, 0.6, 0.8, 1.0]
            shake.duration = 0.26
            searchCapsule.layer?.add(shake, forKey: "pathShake")
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pathFeedbackLabel.isHidden = true
            if self.isPathSearchActive {
                self.capsuleTintLayer.borderWidth = 1
                self.capsuleTintLayer.borderColor = NSColor(calibratedRed: 0.33, green: 0.65, blue: 0.53, alpha: 0.78).cgColor
            } else {
                self.capsuleTintLayer.borderWidth = self.isFullScreenMode ? 0.5 : 1
                self.capsuleTintLayer.borderColor = NSColor.white.withAlphaComponent(self.isFullScreenMode ? 0.28 : 0.20).cgColor
            }
        }
        pathFeedbackHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }

    private func clearPathFeedback() {
        pathFeedbackHideWorkItem?.cancel()
        pathFeedbackHideWorkItem = nil
        pathFeedbackLabel.isHidden = true
    }

    func focusSearch(clear: Bool = false) {
        if clear {
            searchField.stringValue = ""
            clearButton.isHidden = true
            setPathSearchActive(false)
            onSearchChanged?("")
        }
        window?.makeFirstResponder(searchField)
    }

    /// 面板未聚焦输入框时收到 ⌘V：自动聚焦搜索框并粘贴（保留已有文本，不无故清空）
    func pasteIntoSearchField() {
        if !(window?.firstResponder is NSTextView) || searchField.currentEditor() == nil {
            window?.makeFirstResponder(searchField)
            if let editor = searchField.currentEditor() {
                let len = (editor.string as NSString).length
                editor.selectedRange = NSRange(location: len, length: 0)
            }
        }
        if let editor = searchField.currentEditor() {
            editor.paste(nil)
        } else if let raw = NSPasteboard.general.string(forType: .string), !raw.isEmpty {
            let singleLine = raw.components(separatedBy: .newlines).joined(separator: " ")
            appendSearchText(singleLine)
        }
    }

    func appendSearchText(_ text: String) {
        if window?.firstResponder !== searchField.currentEditor() {
            window?.makeFirstResponder(searchField)
        }
        searchField.stringValue += text
        clearButton.isHidden = searchField.stringValue.isEmpty
        clearPathFeedback()
        onSearchChanged?(searchField.stringValue)
        needsLayout = true
    }

    func controlTextDidChange(_ obj: Notification) {
        let text = searchField.stringValue
        clearButton.isHidden = text.isEmpty
        clearPathFeedback()
        onSearchChanged?(text)
        needsLayout = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            onSearchSubmit?()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:))
            || commandSelector == #selector(NSResponder.complete(_:)) {
            (window as? LaunchPanel)?.onEscapePressed?()
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            (window as? LaunchPanel)?.onArrowPressed?(0, -1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            (window as? LaunchPanel)?.onArrowPressed?(0, 1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveLeft(_:)) && searchField.stringValue.isEmpty {
            (window as? LaunchPanel)?.onArrowPressed?(-1, 0)
            return true
        }
        if commandSelector == #selector(NSResponder.moveRight(_:)) && searchField.stringValue.isEmpty {
            (window as? LaunchPanel)?.onArrowPressed?(1, 0)
            return true
        }
        return false
    }

    // MARK: - 鼠标与右键菜单

    override func mouseDown(with event: NSEvent) {
        // 只有左键点击空白区域才触发关闭；右键交给 contextual menu
        guard event.buttonNumber == 0 else { return }
        onEmptyBackgroundClick?()
    }

    /// 面板失焦后第一次点击也要生效（启动台类浮窗的标准行为）
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        buildMainMenu?()
    }

    @objc private func handleClearSearch() {
        focusSearch(clear: true)
    }

    @objc private func handleMenuButton() {
        menuButton.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        guard let content = window?.contentView else { return }
        let anchor = menuButton.convert(menuButton.bounds, to: content)
        onOpenMainMenu?(anchor)
    }

    @objc private func handleDotClick(_ sender: NSButton) {
        gridView.goToPage(sender.tag, animated: true)
    }
}

/// 首击即响应的按钮：面板失焦后第一次点击也直接触发 action，
/// 不会被「激活窗口」吞掉（启动台类浮窗的标准行为）。
final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 严格垂直居中的单行 NSTextFieldCell（解决 AppKit 无边框输入框文字偏顶、与两侧图标无法对齐的经典问题）
final class VerticallyCenteredTextFieldCell: NSTextFieldCell {
    private func centeredRect(for bounds: NSRect) -> NSRect {
        let textHeight = cellSize(forBounds: bounds).height
        let yOffset = floor((bounds.height - textHeight) / 2)
        return NSRect(x: bounds.origin.x, y: bounds.origin.y + yOffset, width: bounds.width, height: textHeight)
    }

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        centeredRect(for: super.drawingRect(forBounds: rect))
    }

    override func edit(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: centeredRect(for: rect), in: controlView, editor: textObj, delegate: delegate, event: event)
    }

    override func select(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?, start selStart: Int, length selLength: Int) {
        super.select(withFrame: centeredRect(for: rect), in: controlView, editor: textObj, delegate: delegate, start: selStart, length: selLength)
    }
}
