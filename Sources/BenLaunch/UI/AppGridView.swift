import AppKit

/// 连续多页水平画布网格视图：
/// - 所有页面连续排布在 `pagesStrip` 上，触控板双指滑动与鼠标拖拽 1:1 实时跟手看到下一页滑入，松手弹簧吸附
/// - 配合 LaunchContainerView 的统一手动拖拽状态机实现零闪烁 iOS 级挤位、合入文件夹光环与边缘跨页
final class AppGridView: NSView {
    var onLaunch: ((AppItem) -> Void)?
    var onRevealInFinder: ((AppItem) -> Void)?
    var onAddToDock: ((AppItem) -> Void)?
    var onToggleHidden: ((AppItem) -> Void)?
    var onDropApp: ((String, AppItem) -> Void)?
    var onMergeToNewFolder: ((String, String) -> Void)?
    var onDropPosition: ((String, String, Bool) -> Void)?
    var onRenameFolder: ((AppItem) -> Void)?
    var onDissolveFolder: ((AppItem) -> Void)?
    var onPageChanged: ((Int, Int) -> Void)?
    var onEmptyBackgroundClick: (() -> Void)?
    var mainMenuProvider: (() -> NSMenu?)?
    /// 是否允许拖到其他图标/文件夹上合并（主网格开启，文件夹内部网格关闭）
    var allowsMerge = true

    /// 转发格子手动拖拽事件给 LaunchContainerView 顶层状态机
    var onBeginCellDrag: ((AppIconCellView, NSEvent) -> Void)?
    var onUpdateCellDrag: ((NSEvent) -> Void)?
    var onEndCellDrag: ((NSEvent) -> Void)?

    private let pagesStrip = NSView()
    private let emptyLabel = NSTextField(labelWithString: "没有找到匹配的应用")

    private var items: [AppItem] = []
    private var hiddenIDs: Set<String> = []
    private var columns = 7
    private var rows = 5
    private var iconSize: CGFloat = 76
    private var useLightLabel = false

    private(set) var currentPage = 0
    private(set) var totalPages = 1
    private var selectedIndex: Int?
    private var cells: [AppIconCellView] = []

    // 连续跟手滚动状态
    private var interactiveOffsetX: CGFloat = 0
    private var isScrollTracking = false
    private var lastWheelPageTime: TimeInterval = 0
    private var panStartPoint: NSPoint?
    private var panDeltaX: CGFloat = 0
    private var didPanHorizontally = false

    // 统一手动拖拽预览状态（零 feedback loop + 0.12s 挤位防抖，绝不把文件夹挤跑）
    private var activeDragID: String?
    private var previewInsertGlobalIndex: Int?
    private var pendingInsertGlobalIndex: Int?
    private var reorderDebounceTimer: Timer?
    private var mergeTargetCell: AppIconCellView?
    private var edgeHoverDirection: Int = 0
    private var edgeHoverTimer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        pagesStrip.wantsLayer = true
        addSubview(pagesStrip)

        emptyLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        emptyLabel.textColor = NSColor.secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        addSubview(emptyLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(
        items: [AppItem],
        hiddenIDs: Set<String>,
        columns: Int,
        rows: Int,
        iconSize: CGFloat,
        useLightLabel: Bool,
        resetPage: Bool,
        emptyMessage: String = "没有找到匹配的应用"
    ) {
        self.items = items
        self.hiddenIDs = hiddenIDs
        self.columns = max(1, columns)
        self.rows = max(1, rows)
        self.iconSize = iconSize
        self.useLightLabel = useLightLabel

        let perPage = self.columns * self.rows
        self.totalPages = max(1, Int(ceil(Double(items.count) / Double(perPage))))

        if resetPage {
            currentPage = 0
            selectedIndex = nil
        } else if currentPage >= totalPages {
            currentPage = max(0, totalPages - 1)
        }

        emptyLabel.stringValue = emptyMessage
        emptyLabel.textColor = useLightLabel
            ? NSColor.white.withAlphaComponent(0.75)
            : NSColor.secondaryLabelColor
        emptyLabel.isHidden = !items.isEmpty

        rebuildAllCells()
        applyStripPosition(animated: false)
        onPageChanged?(currentPage, totalPages)
    }

    func goToPage(_ page: Int, animated: Bool = true) {
        let clamped = min(max(page, 0), max(0, totalPages - 1))
        let changed = clamped != currentPage
        currentPage = clamped
        interactiveOffsetX = 0
        if changed {
            selectedIndex = nil
        }
        applyStripPosition(animated: animated)
        updateVisiblePagesAndIcons()
        if changed {
            onPageChanged?(currentPage, totalPages)
        }
    }

    func nextPage() { goToPage(currentPage + 1, animated: true) }
    func previousPage() { goToPage(currentPage - 1, animated: true) }

    func handleArrowKey(dx: Int, dy: Int) {
        let pageItems = currentPageItems()
        guard !pageItems.isEmpty else { return }

        if let current = selectedIndex {
            var next = current + dx + dy * columns
            if next < 0 {
                if currentPage > 0 {
                    previousPage()
                    selectedIndex = max(0, currentPageItems().count - 1)
                    updateSelectionVisuals()
                }
                return
            }
            if next >= pageItems.count {
                if currentPage < totalPages - 1 {
                    nextPage()
                    selectedIndex = 0
                    updateSelectionVisuals()
                }
                return
            }
            next = min(max(next, 0), pageItems.count - 1)
            selectedIndex = next
        } else {
            selectedIndex = 0
        }
        updateSelectionVisuals()
    }

    func launchSelectedOrFirst() -> Bool {
        let pageItems = currentPageItems()
        guard !pageItems.isEmpty else { return false }
        let idx = selectedIndex ?? 0
        guard idx >= 0 && idx < pageItems.count else { return false }
        onLaunch?(pageItems[idx])
        return true
    }

    private func currentPageItems() -> [AppItem] {
        let perPage = columns * rows
        let start = currentPage * perPage
        guard start < items.count else { return [] }
        let end = min(start + perPage, items.count)
        return Array(items[start..<end])
    }

    private func rebuildAllCells() {
        cancelManualDrag()
        cells.forEach { $0.removeFromSuperview() }
        cells.removeAll()

        for item in items {
            let cell = AppIconCellView(
                item: item,
                iconSize: iconSize,
                isHiddenApp: hiddenIDs.contains(item.id),
                useLightLabel: useLightLabel
            )
            cell.onLaunch = onLaunch
            cell.onRevealInFinder = onRevealInFinder
            cell.onAddToDock = onAddToDock
            cell.onToggleHidden = onToggleHidden
            cell.onRenameFolder = onRenameFolder
            cell.onDissolveFolder = onDissolveFolder
            cell.onBeginManualDrag = { [weak self] draggedCell, event in
                self?.onBeginCellDrag?(draggedCell, event)
            }
            cell.onUpdateManualDrag = { [weak self] event in
                self?.onUpdateCellDrag?(event)
            }
            cell.onEndManualDrag = { [weak self] event in
                self?.onEndCellDrag?(event)
            }
            pagesStrip.addSubview(cell)
            cells.append(cell)
        }

        layoutStripAndCells(animated: false)
        updateSelectionVisuals()
        updateVisiblePagesAndIcons()
    }

    /// 仅显示当前页与左右相邻页的 cell（大幅减少远端页离屏 CALayer 合成开销），
    /// 并按「当前页 .veryHigh → 相邻页 .normal → 其余页 .low」分级调度图标加载
    private func updateVisiblePagesAndIcons() {
        let perPage = max(1, columns * rows)
        for (idx, cell) in cells.enumerated() {
            let page = idx / perPage
            let dist = abs(page - currentPage)
            let shouldShow = dist <= 1
            if cell.isHidden == shouldShow {
                cell.isHidden = !shouldShow
            }
            if dist == 0 {
                cell.ensureIconLoaded(priority: .veryHigh)
            } else if dist == 1 {
                cell.ensureIconLoaded(priority: .normal)
            } else {
                cell.ensureIconLoaded(priority: .low)
            }
        }
    }

    private func updateSelectionVisuals() {
        let perPage = columns * rows
        let start = currentPage * perPage
        for (idx, cell) in cells.enumerated() {
            let inCurrentPage = idx >= start && idx < start + perPage
            cell.isKeyboardSelected = inCurrentPage && ((idx - start) == selectedIndex)
        }
    }

    override func layout() {
        super.layout()
        emptyLabel.frame = NSRect(x: 20, y: bounds.midY - 14, width: max(100, bounds.width - 40), height: 28)
        layoutStripAndCells(animated: false)
        applyStripPosition(animated: false)
    }

    private func layoutStripAndCells(animated: Bool) {
        let b = bounds
        guard b.width > 0 && b.height > 0 else { return }

        let perPage = columns * rows
        let stripWidth = floor(b.width) * CGFloat(max(1, totalPages))
        let targetOriginX = (-CGFloat(currentPage) * floor(b.width) + interactiveOffsetX).rounded()
        if pagesStrip.frame.size != NSSize(width: stripWidth, height: b.height) {
            pagesStrip.frame = NSRect(x: targetOriginX, y: 0, width: stripWidth, height: b.height)
        }

        let horizontalPadding: CGFloat = 12
        let verticalPadding: CGFloat = 8
        let usableWidth = max(10, b.width - horizontalPadding * 2)
        let usableHeight = max(10, b.height - verticalPadding * 2)
        let cellW = usableWidth / CGFloat(columns)
        let cellH = usableHeight / CGFloat(rows)

        // 计算视觉顺序：拖拽期间若处于挤位模式，把拖拽源移到 previewInsertGlobalIndex（来自外部时留出空位）
        var ordered: [AppIconCellView?] = cells.map { $0 }
        if let dragID = activeDragID, let insertIdx = previewInsertGlobalIndex {
            let dragCell: AppIconCellView?
            if let existingIdx = ordered.firstIndex(where: { $0?.item.id == dragID }) {
                dragCell = ordered.remove(at: existingIdx)
            } else {
                dragCell = nil
            }
            let clamped = min(ordered.count, max(0, insertIdx))
            ordered.insert(dragCell, at: clamped)
        }

        let applyFrames = {
            let pageW = floor(b.width)
            for (globalIdx, maybeCell) in ordered.enumerated() {
                guard let cell = maybeCell else { continue }
                let page = globalIdx / perPage
                if abs(page - self.currentPage) <= 1 && cell.isHidden {
                    cell.isHidden = false
                }
                let inPageIdx = globalIdx % perPage
                let row = inPageIdx / self.columns
                let col = inPageIdx % self.columns
                let x = CGFloat(page) * pageW + horizontalPadding + CGFloat(col) * cellW
                let y = b.height - verticalPadding - CGFloat(row + 1) * cellH
                let targetFrame = NSRect(x: x, y: y, width: cellW, height: cellH).integral
                if animated {
                    cell.animator().frame = targetFrame
                } else {
                    cell.frame = targetFrame
                }
            }
        }

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.24
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                ctx.allowsImplicitAnimation = true
                applyFrames()
            }
        } else {
            applyFrames()
        }
    }

    private func applyStripPosition(animated: Bool) {
        let pageW = floor(bounds.width)
        guard pageW > 0 else { return }
        let targetX = (-CGFloat(currentPage) * pageW + interactiveOffsetX).rounded()
        var targetFrame = pagesStrip.frame
        targetFrame.origin.x = targetX
        targetFrame.origin.y = 0

        // 使用 NSView.frame.origin.x 而不是 CALayer.transform：
        // 1) 所有页的 cell.convert(..., to: nil) 坐标 100% 精准，跨页拖进文件夹不再坐标偏移；
        // 2) 严格整数像素对齐，避免 CALayer.transform 亚像素重采样导致图标发虚。
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.28
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                ctx.allowsImplicitAnimation = true
                pagesStrip.animator().frame = targetFrame
            }
        } else {
            pagesStrip.frame = targetFrame
        }
    }

    // MARK: - 统一手动拖拽 API（由 LaunchContainerView 顶层状态机调用）

    func cell(withID id: String) -> AppIconCellView? {
        cells.first { $0.item.id == id }
    }

    func updateManualDrag(dragID: String, isFolder: Bool, windowPoint: NSPoint) {
        activeDragID = dragID
        updateEdgeHoverPaging(atWindowPoint: windowPoint)

        // 1) 优先检测是否悬停在当前页某个非自身图标/文件夹的合入区：
        //    命中合并区时冻结当前网格视觉位置（绝不清零 previewInsertGlobalIndex 把目标图标弹跑！）
        if allowsMerge && !isFolder, let hitMerge = hitMergeTargetCell(dragID: dragID, windowPoint: windowPoint) {
            cancelReorderDebounce()
            if mergeTargetCell !== hitMerge {
                mergeTargetCell?.setMergeHighlighted(false)
                mergeTargetCell = hitMerge
                hitMerge.setMergeHighlighted(true)
            }
            return
        }

        // 不在合并区：取消合并光环
        if let old = mergeTargetCell {
            old.setMergeHighlighted(false)
            mergeTargetCell = nil
        }

        // 2) 按静态数学网格槽位计算挤位位置，加 0.16s 防抖：经过其他图标缝隙时不会误把目标提前挤跑
        let local = convert(windowPoint, from: nil)
        guard let inPageSlot = staticSlotIndex(at: local) else {
            cancelReorderDebounce()
            return
        }
        let perPage = columns * rows
        let globalSlot = min(cells.count, currentPage * perPage + inPageSlot)
        if previewInsertGlobalIndex == globalSlot {
            cancelReorderDebounce()
            return
        }
        guard pendingInsertGlobalIndex != globalSlot else { return }
        cancelReorderDebounce()
        pendingInsertGlobalIndex = globalSlot
        reorderDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: false) { [weak self] _ in
            guard let self = self, self.activeDragID != nil, self.mergeTargetCell == nil else { return }
            self.previewInsertGlobalIndex = globalSlot
            self.pendingInsertGlobalIndex = nil
            self.layoutStripAndCells(animated: true)
        }
    }

    /// 松手结算：返回浮空图标应飞往的窗口坐标矩形 + 动画完成后执行的模型提交闭包
    func finishManualDrag(dragID: String, isFolder: Bool, windowPoint: NSPoint) -> (targetFrameInWindow: NSRect?, commit: () -> Void) {
        cancelEdgeHoverPaging()
        cancelReorderDebounce()

        // 情况 A：合入文件夹或合并新建文件夹
        let resolvedMergeTarget = allowsMerge && !isFolder
            ? (mergeTargetCell ?? hitMergeTargetCell(dragID: dragID, windowPoint: windowPoint))
            : nil
        if let target = resolvedMergeTarget, target.item.id != dragID {
            let destRect = target.iconFrameInWindow
            target.setMergeHighlighted(false)
            mergeTargetCell = nil
            activeDragID = nil
            previewInsertGlobalIndex = nil
            let targetItem = target.item
            return (destRect, { [weak self] in
                if targetItem.isFolder {
                    self?.onDropApp?(dragID, targetItem)
                } else {
                    self?.onMergeToNewFolder?(dragID, targetItem.id)
                }
            })
        }

        // 情况 B：按当前挤位插槽落位
        let perPage = columns * rows
        let local = convert(windowPoint, from: nil)
        let resolvedGlobal = previewInsertGlobalIndex ?? (staticSlotIndex(at: local).map { currentPage * perPage + $0 })
        let destRect = resolvedGlobal.flatMap { slotIconFrameInWindow(globalIndex: $0) }

        let others = cells.filter { $0.item.id != dragID }
        let commit: () -> Void
        if let slot = resolvedGlobal, !others.isEmpty {
            let clamped = min(others.count, max(0, slot))
            if clamped < others.count {
                let targetID = others[clamped].item.id
                commit = { [weak self] in self?.onDropPosition?(dragID, targetID, false) }
            } else {
                let targetID = others.last!.item.id
                commit = { [weak self] in self?.onDropPosition?(dragID, targetID, true) }
            }
        } else {
            commit = {}
        }

        activeDragID = nil
        previewInsertGlobalIndex = nil
        mergeTargetCell?.setMergeHighlighted(false)
        mergeTargetCell = nil
        return (destRect, commit)
    }

    func cancelManualDrag() {
        cancelEdgeHoverPaging()
        cancelReorderDebounce()
        mergeTargetCell?.setMergeHighlighted(false)
        mergeTargetCell = nil
        let hadPreview = activeDragID != nil || previewInsertGlobalIndex != nil
        activeDragID = nil
        previewInsertGlobalIndex = nil
        if hadPreview {
            layoutStripAndCells(animated: true)
        }
    }

    private func cancelReorderDebounce() {
        pendingInsertGlobalIndex = nil
        reorderDebounceTimer?.invalidate()
        reorderDebounceTimer = nil
    }

    private func hitMergeTargetCell(dragID: String, windowPoint: NSPoint) -> AppIconCellView? {
        let visibleGridRectInWindow = convert(bounds, to: nil)
        guard visibleGridRectInWindow.contains(windowPoint) else { return nil }

        // 优先检查当前已锁定的合并目标（加 6pt 滞后防抖，避免在边缘轻微移动时闪烁丢失）
        if let current = mergeTargetCell, current.item.id != dragID {
            let iconRect = current.iconFrameInWindow
            if visibleGridRectInWindow.intersects(iconRect) {
                let pad: CGFloat = current.item.isFolder ? 16 : 8
                if iconRect.insetBy(dx: -pad, dy: -pad).contains(windowPoint) {
                    return current
                }
            }
        }

        // 遍历所有当前页可视区域内的非自身格子（兼容挤位或跨页拖拽后的视觉位置）：
        // - 文件夹：整个图标外扩 14pt 都是合入热区
        // - 普通应用图标：整个图标本体外扩 4pt 都是合并建文件夹热区，图标之间的缝隙用于排序挤位
        var bestCell: AppIconCellView?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for cell in cells {
            guard cell.item.id != dragID else { continue }
            let iconRect = cell.iconFrameInWindow
            guard visibleGridRectInWindow.intersects(iconRect) else { continue }

            let pad: CGFloat = cell.item.isFolder ? 14 : 4
            let hitRect = iconRect.insetBy(dx: -pad, dy: -pad)
            if hitRect.contains(windowPoint) {
                let dist = hypot(windowPoint.x - iconRect.midX, windowPoint.y - iconRect.midY)
                if dist < bestDistance {
                    bestDistance = dist
                    bestCell = cell
                }
            }
        }
        return bestCell
    }

    private func staticSlotIndex(at point: NSPoint) -> Int? {
        let b = bounds
        let horizontalPadding: CGFloat = 12
        let verticalPadding: CGFloat = 8
        let usableWidth = max(10, b.width - horizontalPadding * 2)
        let usableHeight = max(10, b.height - verticalPadding * 2)
        guard point.x >= horizontalPadding - 24, point.x <= b.width - horizontalPadding + 24,
              point.y >= verticalPadding - 24, point.y <= b.height - verticalPadding + 24 else {
            return nil
        }
        let cellW = usableWidth / CGFloat(columns)
        let cellH = usableHeight / CGFloat(rows)
        let col = min(columns - 1, max(0, Int((point.x - horizontalPadding) / cellW)))
        let rowFromTop = min(rows - 1, max(0, Int((b.height - verticalPadding - point.y) / cellH)))
        return rowFromTop * columns + col
    }

    private func slotIconFrameInWindow(globalIndex: Int) -> NSRect? {
        let b = bounds
        guard b.width > 0 && b.height > 0 else { return nil }
        let perPage = columns * rows
        let inPage = max(0, globalIndex % perPage)
        let horizontalPadding: CGFloat = 12
        let verticalPadding: CGFloat = 8
        let usableWidth = max(10, b.width - horizontalPadding * 2)
        let usableHeight = max(10, b.height - verticalPadding * 2)
        let cellW = usableWidth / CGFloat(columns)
        let cellH = usableHeight / CGFloat(rows)
        let row = inPage / columns
        let col = inPage % columns
        let cellRect = NSRect(
            x: horizontalPadding + CGFloat(col) * cellW,
            y: b.height - verticalPadding - CGFloat(row + 1) * cellH,
            width: cellW,
            height: cellH
        )
        let resolvedIcon = max(36, min(iconSize, min(cellW - 20, cellH - 34)))
        let labelGap: CGFloat = 14
        let totalH = resolvedIcon + labelGap + 18
        let startY = (cellH - totalH) / 2
        let labelMaxY = max(6, startY) + 18
        let iconLocal = NSRect(
            x: cellRect.minX + (cellW - resolvedIcon) / 2,
            y: cellRect.minY + labelMaxY + labelGap,
            width: resolvedIcon,
            height: resolvedIcon
        )
        return convert(iconLocal, to: nil)
    }

    private func updateEdgeHoverPaging(atWindowPoint winPt: NSPoint) {
        guard totalPages > 1 else {
            cancelEdgeHoverPaging()
            return
        }
        let winWidth = window?.contentView?.bounds.width ?? bounds.width
        let edgeZone: CGFloat = max(88, winWidth * 0.055)
        let desiredDir: Int
        if winPt.x < edgeZone && currentPage > 0 {
            desiredDir = -1
        } else if winPt.x > winWidth - edgeZone && currentPage < totalPages - 1 {
            desiredDir = 1
        } else {
            desiredDir = 0
        }
        if desiredDir == 0 {
            cancelEdgeHoverPaging()
            return
        }
        guard desiredDir != edgeHoverDirection else { return }
        cancelEdgeHoverPaging()
        edgeHoverDirection = desiredDir
        edgeHoverTimer = Timer.scheduledTimer(withTimeInterval: 0.36, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            let dir = self.edgeHoverDirection
            self.cancelEdgeHoverPaging()
            if dir < 0 {
                self.previousPage()
            } else if dir > 0 {
                self.nextPage()
            }
        }
    }

    private func cancelEdgeHoverPaging() {
        edgeHoverDirection = 0
        edgeHoverTimer?.invalidate()
        edgeHoverTimer = nil
    }

    // MARK: - 实时跟手触控板滑动 & 鼠标滚轮翻页

    override func scrollWheel(with event: NSEvent) {
        guard totalPages > 1 else { return }

        // 触控板精准手势：1:1 实时跟手推动整条 pagesStrip，抬手弹簧吸附
        if event.hasPreciseScrollingDeltas {
            if event.phase == .began {
                isScrollTracking = true
                interactiveOffsetX = 0
            }
            if event.phase == .began || event.phase == .changed {
                let delta = abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY)
                    ? event.scrollingDeltaX
                    : event.scrollingDeltaY
                let rawNext = interactiveOffsetX + delta
                let atLeading = currentPage == 0 && rawNext > 0
                let atTrailing = currentPage == totalPages - 1 && rawNext < 0
                interactiveOffsetX = (atLeading || atTrailing) ? rawNext * 0.28 : rawNext
                applyStripPosition(animated: false)
                return
            }
            if event.phase == .ended || event.phase == .cancelled {
                guard isScrollTracking else { return }
                isScrollTracking = false
                let threshold = min(110, max(56, bounds.width * 0.09))
                if interactiveOffsetX <= -threshold && currentPage < totalPages - 1 {
                    nextPage()
                } else if interactiveOffsetX >= threshold && currentPage > 0 {
                    previousPage()
                } else {
                    interactiveOffsetX = 0
                    applyStripPosition(animated: true)
                }
                return
            }
            return
        }

        // 普通鼠标滚轮：节流平滑翻页
        let now = CACurrentMediaTime()
        guard now - lastWheelPageTime >= 0.28 else { return }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            ? event.scrollingDeltaX
            : event.scrollingDeltaY
        if delta <= -2 {
            lastWheelPageTime = now
            nextPage()
        } else if delta >= 2 {
            lastWheelPageTime = now
            previousPage()
        }
    }

    // MARK: - 空白处鼠标拖曳实时跟手翻页

    override func mouseDown(with event: NSEvent) {
        guard event.buttonNumber == 0 else { return }
        panStartPoint = convert(event.locationInWindow, from: nil)
        panDeltaX = 0
        didPanHorizontally = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = panStartPoint else { return }
        let now = convert(event.locationInWindow, from: nil)
        let dx = now.x - start.x
        let dy = now.y - start.y
        if !didPanHorizontally {
            guard hypot(dx, dy) > 6 else { return }
            didPanHorizontally = true
        }
        guard totalPages > 1 else { return }

        let atLeading = currentPage == 0 && dx > 0
        let atTrailing = currentPage == totalPages - 1 && dx < 0
        interactiveOffsetX = (atLeading || atTrailing) ? dx * 0.28 : dx
        panDeltaX = dx
        applyStripPosition(animated: false)
    }

    override func mouseUp(with event: NSEvent) {
        guard panStartPoint != nil else { return }
        let dx = panDeltaX
        let panned = didPanHorizontally
        panStartPoint = nil
        panDeltaX = 0
        didPanHorizontally = false

        if !panned {
            onEmptyBackgroundClick?()
            return
        }

        let threshold = min(100, max(56, bounds.width * 0.08))
        if dx <= -threshold && currentPage < totalPages - 1 {
            nextPage()
        } else if dx >= threshold && currentPage > 0 {
            previousPage()
        } else {
            interactiveOffsetX = 0
            applyStripPosition(animated: true)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        mainMenuProvider?()
    }
}
