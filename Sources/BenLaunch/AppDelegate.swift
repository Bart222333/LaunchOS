import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var settings = PersistenceStore.shared.loadSettings()
    private var layout = PersistenceStore.shared.loadLayout()

    private var allApps: [AppItem] = []
    private var searchQuery: String = ""

    private let panel = LaunchPanel()
    private let containerView = LaunchContainerView()
    private var statusItem: NSStatusItem?
    private var settingsController: SettingsWindowController?

    private var isPanelVisible = false
    private var currentFolder: AppItem?
    /// 若用户正从某个文件夹拖出图标并在主网格落位，记录源文件夹 ID 以便先移出再挤入指定位置
    private var draggingOutOfFolderID: String?

    // 路径输入后台探测状态（避免 /Volumes 离线挂载卷阻塞主线程）
    private struct ResolvedPathInfo: Equatable {
        let url: URL
        let openAsDirectory: Bool
    }
    private let pathProbeQueue = DispatchQueue(label: "local.bart222.BenLaunch.path-probe", qos: .userInitiated)
    private var pathProbeWorkItem: DispatchWorkItem?
    private var pathProbeGeneration: UInt64 = 0
    private var isProbingPath = false
    private var resolvedPathQuery = ""
    private var resolvedPathInfo: ResolvedPathInfo?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 单实例保护：防止从不同路径（如 /Applications 与 dist/）或 open -n 启动多个实例抢占热键与配置
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier ?? "local.bart222.BenLaunch"
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != selfPID && !$0.isTerminated }
        if let existing {
            existing.activate(options: [.activateIgnoringOtherApps])
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.regular)
        setupMainMenu()
        setupPanel()
        updateStatusItem()
        registerHotKey()
        setupTrackpadGestures()

        // 零等待冷启动：先同步加载磁盘元数据缓存（过滤掉已卸载不存在的路径），再后台异步扫描增量同步
        let fm = FileManager.default
        let cachedApps = PersistenceStore.shared.loadAppsCache().filter { fm.fileExists(atPath: $0.path) }
        if !cachedApps.isEmpty {
            self.rawApps = cachedApps
            self.allApps = self.buildGridItems(from: cachedApps)
            AppScanner.shared.preloadIcons(for: cachedApps)
        }

        AppScanner.shared.startWatchingDirectories { [weak self] in
            self?.reloadApps(resetPage: false)
        }

        showPanel()
        reloadApps(resetPage: cachedApps.isEmpty)
        UpdateChecker.shared.checkInBackgroundIfNeeded()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        togglePanel()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        HotKeyManager.shared.unregister()
        TrackpadGestureManager.shared.setEnabled(false)
        AppScanner.shared.stopWatchingDirectories()
        PersistenceStore.shared.saveSettings(settings)
        PersistenceStore.shared.saveLayout(layout)
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "关于 BenLaunch", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem(title: "检查更新…", action: #selector(handleCheckForUpdates), keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ","))
        appMenu.addItem(NSMenuItem(title: "刷新应用列表", action: #selector(handleRefreshApps), keyEquivalent: "r"))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "退出 BenLaunch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "显示")
        viewMenu.addItem(NSMenuItem(title: "切换窗口 / 全屏模式", action: #selector(toggleDisplayMode), keyEquivalent: "f"))
        viewMenuItem.submenu = viewMenu

        NSApp.mainMenu = mainMenu
    }

    private func setupPanel() {
        panel.delegate = self
        panel.contentView = containerView

        panel.onEscapePressed = { [weak self] in
            guard let self = self else { return }
            if self.currentFolder != nil {
                self.closeFolder()
            } else if !self.containerView.searchField.stringValue.isEmpty {
                self.containerView.focusSearch(clear: true)
            } else {
                self.hidePanel()
            }
        }
        panel.onArrowPressed = { [weak self] dx, dy in
            guard let self = self else { return }
            if self.currentFolder != nil {
                self.containerView.folderOverlay.grid.handleArrowKey(dx: dx, dy: dy)
            } else {
                self.containerView.gridView.handleArrowKey(dx: dx, dy: dy)
            }
        }
        panel.onEnterPressed = { [weak self] in
            guard let self = self else { return }
            if self.currentFolder != nil {
                _ = self.containerView.folderOverlay.grid.launchSelectedOrFirst()
            } else {
                self.handleSearchSubmit()
            }
        }
        panel.onPrintableKey = { [weak self] chars in
            guard let self = self, self.currentFolder == nil else { return }
            self.containerView.appendSearchText(chars)
        }
        panel.onCommandPaste = { [weak self] in
            guard let self = self, self.currentFolder == nil else { return }
            self.containerView.pasteIntoSearchField()
        }

        containerView.onSearchChanged = { [weak self] query in
            guard let self = self else { return }
            self.handleSearchQueryChanged(query)
        }
        containerView.onSearchSubmit = { [weak self] in
            guard let self = self else { return }
            self.handleSearchSubmit()
        }
        containerView.onOpenMainMenu = { [weak self] anchor in
            self?.presentMainMenu(at: anchor)
        }
        containerView.buildMainMenu = { [weak self] in
            self?.buildMainMenu()
        }
        containerView.folderOverlay.onClose = { [weak self] in
            self?.closeFolder()
        }
        containerView.folderOverlay.onRenameFolder = { [weak self] folderID, newName in
            self?.renameFolder(folderID, newName: newName)
        }
        containerView.folderOverlay.grid.onLaunch = { [weak self] item in
            self?.launchApp(item)
        }
        containerView.folderOverlay.grid.onRevealInFinder = { item in
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
        }
        containerView.folderOverlay.grid.onAddToDock = { [weak self] item in
            self?.addAppToDock(item)
        }
        containerView.folderOverlay.grid.onToggleHidden = { [weak self] item in
            self?.toggleHidden(item)
        }
        containerView.folderOverlay.grid.onDropPosition = { [weak self] dragID, targetID, insertAfter in
            self?.reorderAppInCurrentFolder(dragID, targetID: targetID, insertAfter: insertAfter)
        }
        containerView.folderOverlay.onDropOutside = { [weak self] appID in
            self?.moveAppOutOfFolder(appID)
        }
        containerView.folderOverlay.onExitForDragOut = { [weak self] _ in
            guard let self = self, let folder = self.currentFolder else { return }
            self.draggingOutOfFolderID = folder.id
            self.closeFolder(animated: true)
        }
        containerView.gridView.onDropApp = { [weak self] appID, folder in
            self?.moveAppToFolder(appID, folderID: folder.id)
        }
        containerView.gridView.onMergeToNewFolder = { [weak self] dragID, targetID in
            self?.mergeAppsIntoNewFolder(dragID, targetID: targetID)
        }
        containerView.gridView.onDropPosition = { [weak self] dragID, targetID, insertAfter in
            self?.moveAppToPosition(dragID, targetID: targetID, insertAfter: insertAfter)
        }
        containerView.gridView.onRenameFolder = { [weak self] folder in
            guard let self = self else { return }
            self.openFolder(folder)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
                self?.containerView.folderOverlay.beginRenaming()
            }
        }
        containerView.gridView.onDissolveFolder = { [weak self] folder in
            self?.dissolveFolder(folder)
        }
        containerView.onEmptyBackgroundClick = { [weak self] in
            guard let self = self else { return }
            if !self.settings.preventClickEmptyDismiss {
                self.hidePanel()
            }
        }
        containerView.onDragCancelledOrHandedOff = { [weak self] in
            self?.draggingOutOfFolderID = nil
        }

        containerView.gridView.onLaunch = { [weak self] item in
            self?.launchApp(item)
        }
        containerView.gridView.onRevealInFinder = { item in
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
        }
        containerView.gridView.onAddToDock = { [weak self] item in
            self?.addAppToDock(item)
        }
        containerView.gridView.onToggleHidden = { [weak self] item in
            self?.toggleHidden(item)
        }
        containerView.gridView.onPageChanged = { [weak self] current, total in
            self?.containerView.updatePageDots(current: current, total: total)
        }
        // 右键网格空白处也弹主菜单（菜单查找沿响应链上行）
        containerView.gridView.mainMenuProvider = { [weak self] in
            self?.buildMainMenu()
        }

        applyDisplayModeAppearance()
    }

    private func updateStatusItem() {
        if settings.showMenuBarIcon {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
                item.button?.image = NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "BenLaunch")
                item.button?.toolTip = "BenLaunch（左键唤起，右键菜单）"
                item.button?.target = self
                item.button?.action = #selector(handleStatusItemClick(_:))
                item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
                statusItem = item
            }
        } else {
            if let existing = statusItem {
                NSStatusBar.system.removeStatusItem(existing)
                statusItem = nil
            }
        }
    }

    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePanel()
            return
        }
        if event.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(NSMenuItem(title: isPanelVisible ? "隐藏启动台" : "显示启动台", action: #selector(togglePanel), keyEquivalent: ""))
            let modeTitle = settings.displayMode == .window ? "切换到全屏模式" : "切换到窗口模式"
            menu.addItem(NSMenuItem(title: modeTitle, action: #selector(toggleDisplayMode), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: "刷新应用列表", action: #selector(handleRefreshApps), keyEquivalent: ""))
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: "检查更新…", action: #selector(handleCheckForUpdates), keyEquivalent: ""))
            menu.addItem(NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ","))
            menu.addItem(NSMenuItem(title: "退出 BenLaunch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
            statusItem?.menu = menu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil
        } else {
            togglePanel()
        }
    }

    private func registerHotKey() {
        HotKeyManager.shared.register(
            keyCode: settings.hotKeyCode,
            modifiers: settings.hotKeyModifiers,
            enableMacroHotKeys: settings.enableVgnMacroHotKeys
        ) { [weak self] in
            self?.togglePanel()
        }
    }

    /// 触控板捏合手势（仅在面板已打开时生效，防止浏览器/看图软件双指缩放误触）：
    /// - 打开文件夹时：双指捏合退出文件夹回到主网格
    /// - 在主网格时：双指外扩（放大）平滑收起启动台
    private func setupTrackpadGestures() {
        TrackpadGestureManager.shared.onPinchIn = { [weak self] in
            guard let self = self else { return }
            if self.isPanelVisible && self.panel.isVisible, self.currentFolder != nil {
                self.closeFolder()
            }
        }
        TrackpadGestureManager.shared.onPinchOut = { [weak self] in
            guard let self = self else { return }
            if self.isPanelVisible && self.panel.isVisible {
                if self.currentFolder != nil {
                    self.closeFolder()
                } else {
                    self.hidePanel()
                }
            }
        }
        TrackpadGestureManager.shared.setEnabled(settings.enableTrackpadPinch)
    }

    private func reloadApps(resetPage: Bool, forceRefresh: Bool = false) {
        AppScanner.shared.scanApps { [weak self] apps in
            guard let self = self else { return }
            let changed = (apps != self.rawApps)
            guard changed || resetPage || forceRefresh || self.allApps.isEmpty else { return }
            AppScanner.shared.preloadIcons(for: apps)
            self.rawApps = apps
            self.allApps = self.buildGridItems(from: apps)
            self.refreshGrid(resetPage: resetPage)
        }
    }

    private var rawApps: [AppItem] = []
    /// 扫描时自动归类的文件夹成员（实用工具 / 其他）
    private var baseFolderMembers: [String: Set<String>] = [:]

    /// 「其他」文件夹收录的低频系统应用（对齐原版 LaunchOS）
    private static let otherFolderNames: Set<String> = [
        "QuickTime Player", "Siri", "Stickies", "Image Capture", "Weather",
        "Font Book", "Shortcuts", "Tips", "Podcasts", "TextEdit",
        "Stocks", "Automator", "Dictionary", "VoiceMemos", "Preview",
    ]

    private static let presetFolderKeys = ["实用工具", "其他"]

    /// 主网格 = 未被任何文件夹收录的应用 + 预置文件夹 + 用户新建文件夹
    private func buildGridItems(from apps: [AppItem]) -> [AppItem] {
        let appByID = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
        let utilities = apps.filter { $0.url.path.hasPrefix("/System/Applications/Utilities/") }
        let others = apps.filter {
            !utilities.contains($0)
                && (Self.otherFolderNames.contains($0.englishName) || Self.otherFolderNames.contains($0.name))
        }
        baseFolderMembers = [
            "实用工具": Set(utilities.map(\.id)),
            "其他": Set(others.map(\.id)),
        ]

        let custom = layout.folderCustom ?? [:]
        let removed = layout.folderRemoved ?? [:]
        let userFolders = layout.userFolders ?? []
        let renames = layout.folderRenames ?? [:]

        // 优先归入用户新建文件夹
        var assignedToUserFolder: Set<String> = []
        var builtUserFolders: [AppItem] = []
        for uf in userFolders {
            let members = uf.appIDs.compactMap { id -> AppItem? in
                guard !assignedToUserFolder.contains(id), let app = appByID[id] else { return nil }
                assignedToUserFolder.insert(id)
                return app
            }
            if !members.isEmpty {
                let displayName = renames[uf.id] ?? uf.name
                builtUserFolders.append(Self.makeFolder(id: uf.id, name: displayName, items: members))
            }
        }

        func insidePreset(_ id: String, _ presetKey: String) -> Bool {
            if assignedToUserFolder.contains(id) { return false }
            if baseFolderMembers[presetKey]?.contains(id) == true {
                return !(removed[presetKey]?.contains(id) ?? false)
            }
            return custom[presetKey]?.contains(id) ?? false
        }

        var list = apps.filter { app in
            !app.isFolder
                && !assignedToUserFolder.contains(app.id)
                && !Self.presetFolderKeys.contains { insidePreset(app.id, $0) }
        }

        for presetKey in Self.presetFolderKeys {
            let folderID = "folder:" + presetKey
            var members = apps
                .filter { $0.id != folderID && insidePreset($0.id, presetKey) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if let savedOrder = layout.folderItemOrders?[folderID], !savedOrder.isEmpty {
                let dict = Dictionary(uniqueKeysWithValues: members.map { ($0.id, $0) })
                var orderedIDs = savedOrder.filter { dict[$0] != nil }
                let seen = Set(orderedIDs)
                orderedIDs += members.filter { !seen.contains($0.id) }.map(\.id)
                members = orderedIDs.compactMap { dict[$0] }
            }
            if !members.isEmpty {
                let displayName = renames[folderID] ?? presetKey
                list.append(Self.makeFolder(id: folderID, name: displayName, items: members))
            }
        }

        list.append(contentsOf: builtUserFolders)
        return list
    }

    /// 把应用从所有现有文件夹（预置/用户新建）中移除，供重新归类使用
    private func detachAppFromAllFolders(_ appID: String) {
        var custom = layout.folderCustom ?? [:]
        var removed = layout.folderRemoved ?? [:]
        var userFolders = layout.userFolders ?? []

        for key in custom.keys {
            custom[key]?.removeAll { $0 == appID }
        }
        for presetKey in Self.presetFolderKeys where baseFolderMembers[presetKey]?.contains(appID) == true {
            if !(removed[presetKey]?.contains(appID) ?? false) {
                removed[presetKey, default: []].append(appID)
            }
        }
        for idx in userFolders.indices {
            userFolders[idx].appIDs.removeAll { $0 == appID }
        }

        layout.folderCustom = custom
        layout.folderRemoved = removed
        layout.userFolders = userFolders
        pruneSingletonUserFolders()
    }

    /// 清理只剩 0 或 1 个应用的用户文件夹：自动解散并将最后 1 个应用原地放回原文件夹槽位
    private func pruneSingletonUserFolders() {
        let userFolders = layout.userFolders ?? []
        var kept: [UserFolder] = []
        var order = layout.appOrder

        for uf in userFolders {
            if uf.appIDs.count <= 1 {
                if let lastAppID = uf.appIDs.first {
                    if var currentOrder = order {
                        if let folderIdx = currentOrder.firstIndex(of: uf.id) {
                            currentOrder[folderIdx] = lastAppID
                        } else if !currentOrder.contains(lastAppID) {
                            currentOrder.append(lastAppID)
                        }
                        order = currentOrder
                    }
                } else {
                    order?.removeAll { $0 == uf.id }
                }
                layout.folderRenames?.removeValue(forKey: uf.id)
                layout.folderItemOrders?.removeValue(forKey: uf.id)
            } else {
                kept.append(uf)
            }
        }
        layout.userFolders = kept
        layout.appOrder = order
    }

    /// 把应用拖进任意文件夹（支持预置文件夹和用户新建文件夹）
    private func moveAppToFolder(_ appID: String, folderID: String) {
        draggingOutOfFolderID = nil
        guard !appID.hasPrefix("folder:"), rawApps.contains(where: { $0.id == appID }) else { return }
        detachAppFromAllFolders(appID)

        if folderID.hasPrefix("folder:user:") {
            var userFolders = layout.userFolders ?? []
            if let idx = userFolders.firstIndex(where: { $0.id == folderID }) {
                if !userFolders[idx].appIDs.contains(appID) {
                    userFolders[idx].appIDs.append(appID)
                }
                layout.userFolders = userFolders
            }
        } else {
            let presetKey = String(folderID.dropFirst("folder:".count))
            var custom = layout.folderCustom ?? [:]
            var removed = layout.folderRemoved ?? [:]
            if baseFolderMembers[presetKey]?.contains(appID) == true {
                removed[presetKey]?.removeAll { $0 == appID }
            } else {
                custom[presetKey, default: []].append(appID)
            }
            layout.folderCustom = custom
            layout.folderRemoved = removed
        }

        PersistenceStore.shared.saveLayout(layout)
        rebuildGrid()
    }

    /// 把两个普通应用合并新建为一个自由文件夹（原生 Launchpad 体验）
    private func mergeAppsIntoNewFolder(_ dragID: String, targetID: String) {
        draggingOutOfFolderID = nil
        guard dragID != targetID,
              !dragID.hasPrefix("folder:"),
              !targetID.hasPrefix("folder:"),
              searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              rawApps.contains(where: { $0.id == dragID }),
              rawApps.contains(where: { $0.id == targetID }) else { return }

        let currentOrder = filteredAndSortedApps().map(\.id)
        detachAppFromAllFolders(dragID)
        detachAppFromAllFolders(targetID)

        let newFolderID = "folder:user:\(UUID().uuidString)"
        let newFolder = UserFolder(id: newFolderID, name: "新建文件夹", appIDs: [targetID, dragID])
        var userFolders = layout.userFolders ?? []
        userFolders.append(newFolder)
        layout.userFolders = userFolders

        // 把新文件夹直接放在被拖入的目标图标原位置
        if settings.sortMode != .custom {
            settings.sortMode = .custom
            PersistenceStore.shared.saveSettings(settings)
            settingsController?.update(settings: settings)
        }
        var updatedOrder = currentOrder
        if let targetIdx = updatedOrder.firstIndex(of: targetID) {
            updatedOrder[targetIdx] = newFolderID
        } else {
            updatedOrder.append(newFolderID)
        }
        updatedOrder.removeAll { $0 == dragID }
        layout.appOrder = updatedOrder

        PersistenceStore.shared.saveLayout(layout)
        rebuildGrid()

        if let folderItem = allApps.first(where: { $0.id == newFolderID }) {
            openFolder(folderItem)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.containerView.folderOverlay.beginRenaming()
            }
        }
    }

    /// 重命名任意文件夹（预置或用户新建）
    private func renameFolder(_ folderID: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if var userFolders = layout.userFolders,
           let idx = userFolders.firstIndex(where: { $0.id == folderID }) {
            userFolders[idx].name = trimmed
            layout.userFolders = userFolders
        }
        var renames = layout.folderRenames ?? [:]
        renames[folderID] = trimmed
        layout.folderRenames = renames

        PersistenceStore.shared.saveLayout(layout)
        rebuildGrid()

        if let latest = allApps.first(where: { $0.id == folderID }) {
            currentFolder = latest
            containerView.folderOverlay.present(latest, animated: false)
        }
    }

    /// 从文件夹视图里把应用拖出来（放回主网格；空的用户文件夹自动解散）
    private func moveAppOutOfFolder(_ appID: String) {
        let folderID: String
        let wasFolderOpen: Bool
        if let folder = currentFolder {
            folderID = folder.id
            wasFolderOpen = true
        } else if let draggedID = draggingOutOfFolderID {
            folderID = draggedID
            wasFolderOpen = false
        } else {
            return
        }
        draggingOutOfFolderID = nil

        removeAppFromFolderStorage(appID, folderID: folderID)
        rebuildGrid()
        if wasFolderOpen {
            if let updatedFolder = allApps.first(where: { $0.isFolder && $0.id == folderID }) {
                openFolder(updatedFolder, animated: false)
            } else {
                closeFolder()
            }
        }
    }

    /// 解散文件夹：把文件夹内所有应用放回主网格
    private func dissolveFolder(_ folder: AppItem) {
        let folderID = folder.id
        if folderID.hasPrefix("folder:user:") {
            var userFolders = layout.userFolders ?? []
            userFolders.removeAll { $0.id == folderID }
            layout.userFolders = userFolders
        } else {
            let presetKey = String(folderID.dropFirst("folder:".count))
            var custom = layout.folderCustom ?? [:]
            var removed = layout.folderRemoved ?? [:]
            custom[presetKey] = []
            let presetIDs = Array(baseFolderMembers[presetKey] ?? [])
            removed[presetKey] = presetIDs
            layout.folderCustom = custom
            layout.folderRemoved = removed
        }
        layout.folderRenames?.removeValue(forKey: folderID)
        layout.folderItemOrders?.removeValue(forKey: folderID)
        layout.appOrder?.removeAll { $0 == folderID }

        PersistenceStore.shared.saveLayout(layout)
        if currentFolder?.id == folderID {
            closeFolder()
        }
        rebuildGrid()
    }

    /// 文件夹内部拖拽重排图标顺序（同时支持新建文件夹与预置文件夹）
    private func reorderAppInCurrentFolder(_ dragID: String, targetID: String, insertAfter: Bool) {
        guard dragID != targetID, let folder = currentFolder else { return }

        if folder.id.hasPrefix("folder:user:") {
            guard var userFolders = layout.userFolders,
                  let idx = userFolders.firstIndex(where: { $0.id == folder.id }) else { return }
            var ids = userFolders[idx].appIDs
            guard let from = ids.firstIndex(of: dragID) else { return }
            ids.remove(at: from)
            guard let to = ids.firstIndex(of: targetID) else { return }
            ids.insert(dragID, at: insertAfter ? to + 1 : to)
            userFolders[idx].appIDs = ids
            layout.userFolders = userFolders
        } else {
            var ids = (folder.folderItems ?? []).map(\.id)
            guard let from = ids.firstIndex(of: dragID) else { return }
            ids.remove(at: from)
            guard let to = ids.firstIndex(of: targetID) else { return }
            ids.insert(dragID, at: insertAfter ? to + 1 : to)
            var orders = layout.folderItemOrders ?? [:]
            orders[folder.id] = ids
            layout.folderItemOrders = orders
        }

        PersistenceStore.shared.saveLayout(layout)
        rebuildGrid()

        if let latest = allApps.first(where: { $0.id == folder.id }) {
            openFolder(latest, animated: false)
        }
    }

    private func rebuildGrid() {
        allApps = buildGridItems(from: rawApps)
        refreshGrid(resetPage: false)
    }

    /// 拖到边缘位置：顺移插入重排（比直接交换远距离图标更自然，搜索态禁止改写顺序）
    private func moveAppToPosition(_ dragID: String, targetID: String, insertAfter: Bool) {
        guard dragID != targetID, searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        // 若该图标刚从文件夹拖出，先从源文件夹移除并刷新主网格列表，再精确插入目标位置
        if let srcFolderID = draggingOutOfFolderID {
            draggingOutOfFolderID = nil
            removeAppFromFolderStorage(dragID, folderID: srcFolderID)
            rebuildGrid()
        }

        if settings.sortMode != .custom {
            settings.sortMode = .custom
            PersistenceStore.shared.saveSettings(settings)
            settingsController?.update(settings: settings)
        }
        var order = filteredAndSortedApps().map(\.id)
        guard order.contains(targetID) else { return }
        if let fromIdx = order.firstIndex(of: dragID) {
            order.remove(at: fromIdx)
        }
        guard let toIdx = order.firstIndex(of: targetID) else { return }
        order.insert(dragID, at: insertAfter ? toIdx + 1 : toIdx)

        layout.appOrder = order
        PersistenceStore.shared.saveLayout(layout)
        refreshGrid(resetPage: false)
    }

    private func removeAppFromFolderStorage(_ appID: String, folderID: String) {
        if folderID.hasPrefix("folder:user:") {
            var userFolders = layout.userFolders ?? []
            guard let idx = userFolders.firstIndex(where: { $0.id == folderID }) else { return }
            userFolders[idx].appIDs.removeAll { $0 == appID }
            layout.userFolders = userFolders
            pruneSingletonUserFolders()
        } else {
            let presetKey = String(folderID.dropFirst("folder:".count))
            var custom = layout.folderCustom ?? [:]
            var removed = layout.folderRemoved ?? [:]
            if custom[presetKey]?.contains(appID) == true {
                custom[presetKey]?.removeAll { $0 == appID }
            } else if baseFolderMembers[presetKey]?.contains(appID) == true {
                if !(removed[presetKey]?.contains(appID) ?? false) {
                    removed[presetKey, default: []].append(appID)
                }
            }
            layout.folderCustom = custom
            layout.folderRemoved = removed
        }
        PersistenceStore.shared.saveLayout(layout)
    }

    private static func makeFolder(id: String, name: String, items: [AppItem]) -> AppItem {
        let pinyin = PinyinMatcher.makePinyinIndex(for: name)
        return AppItem(
            id: id,
            url: URL(fileURLWithPath: "/System/Library/CoreServices/\(name).folder"),
            name: name,
            englishName: name,
            bundleID: id,
            pinyinFull: pinyin.full,
            pinyinInitials: pinyin.initials,
            folderItems: items
        )
    }

    private static let pathResultPrefix = "path:"

    /// 判断输入文本是否像本地文件/文件夹路径（无需按快捷键，直接粘贴即可识别）
    private static func looksLikeLocalPath(_ raw: String) -> Bool {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return false }
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")), s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s.hasPrefix("/") || s.hasPrefix("~/") || s == "~" || s.lowercased().hasPrefix("file://")
    }

    /// 判断输入文本是否指向 /Volumes 挂载卷（需额外防抖避免离线网络卷高频阻塞）
    private static func targetsMountedVolumes(_ raw: String) -> Bool {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")), s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if s.lowercased().hasPrefix("file://") {
            s = String(s.dropFirst("file://".count))
        }
        return s == "/Volumes" || s.hasPrefix("/Volumes/")
    }

    /// 在后台线程解析本地路径并判断打开方式（兼容前后引号、file:// URL、~ 展开、终端反斜杠转义）
    private static func resolveLocalPathInfo(from input: String) -> ResolvedPathInfo? {
        var candidate = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if (candidate.hasPrefix("\"") && candidate.hasSuffix("\"")) ||
           (candidate.hasPrefix("'") && candidate.hasSuffix("'")), candidate.count >= 2 {
            candidate = String(candidate.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if candidate.lowercased().hasPrefix("file://") {
            if let fileURL = URL(string: candidate), fileURL.isFileURL {
                candidate = fileURL.path
            } else {
                let dropped = String(candidate.dropFirst("file://".count))
                candidate = dropped.removingPercentEncoding ?? dropped
            }
        }
        let expanded = (candidate as NSString).expandingTildeInPath
        let fm = FileManager.default
        var isDir: ObjCBool = false
        var resolvedURL: URL?
        if fm.fileExists(atPath: expanded, isDirectory: &isDir) {
            resolvedURL = URL(fileURLWithPath: expanded).standardizedFileURL
        } else {
            // 兼容终端复制/拖入产生的反斜杠转义（如空格 "\ "、括号 "\("）
            let unescaped = expanded.replacingOccurrences(of: "\\\\(.)", with: "$1", options: .regularExpression)
            if unescaped != expanded, fm.fileExists(atPath: unescaped, isDirectory: &isDir) {
                resolvedURL = URL(fileURLWithPath: unescaped).standardizedFileURL
            }
        }
        guard let url = resolvedURL else { return nil }
        let isPackage = (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
        let isAppBundle = url.pathExtension.lowercased() == "app"
        return ResolvedPathInfo(url: url, openAsDirectory: isDir.boolValue && !isPackage && !isAppBundle)
    }

    private func handleSearchQueryChanged(_ query: String) {
        searchQuery = query
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPath = Self.looksLikeLocalPath(trimmed)
        containerView.setPathSearchActive(isPath)

        pathProbeWorkItem?.cancel()
        pathProbeWorkItem = nil
        pathProbeGeneration &+= 1
        let gen = pathProbeGeneration

        guard isPath else {
            isProbingPath = false
            resolvedPathQuery = ""
            resolvedPathInfo = nil
            refreshGrid(resetPage: true)
            return
        }

        if resolvedPathQuery == trimmed && !isProbingPath {
            refreshGrid(resetPage: true)
            return
        }

        isProbingPath = true
        resolvedPathQuery = trimmed
        resolvedPathInfo = nil
        refreshGrid(resetPage: true)

        let delay: TimeInterval = Self.targetsMountedVolumes(trimmed) ? 0.18 : 0.0
        let work = DispatchWorkItem { [weak self] in
            let info = Self.resolveLocalPathInfo(from: trimmed)
            DispatchQueue.main.async {
                guard let self = self, self.pathProbeGeneration == gen else { return }
                self.isProbingPath = false
                self.resolvedPathQuery = trimmed
                self.resolvedPathInfo = info
                self.refreshGrid(resetPage: true)
            }
        }
        pathProbeWorkItem = work
        if delay > 0 {
            pathProbeQueue.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            pathProbeQueue.async(execute: work)
        }
    }

    private func handleSearchSubmit() {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.looksLikeLocalPath(trimmed) {
            if resolvedPathQuery == trimmed && !isProbingPath {
                if let info = resolvedPathInfo {
                    openResolvedPath(info)
                } else {
                    containerView.showPathNotFoundFeedback("未找到该路径")
                }
                return
            }
            pathProbeQueue.async { [weak self] in
                let info = Self.resolveLocalPathInfo(from: trimmed)
                DispatchQueue.main.async {
                    guard let self = self,
                          self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
                    self.isProbingPath = false
                    self.resolvedPathQuery = trimmed
                    self.resolvedPathInfo = info
                    if let info {
                        self.openResolvedPath(info)
                    } else {
                        self.refreshGrid(resetPage: true)
                        self.containerView.showPathNotFoundFeedback("未找到该路径")
                    }
                }
            }
            return
        }
        _ = containerView.gridView.launchSelectedOrFirst()
    }

    private func openResolvedPath(_ info: ResolvedPathInfo) {
        containerView.focusSearch(clear: true)
        hidePanel()

        if info.openAsDirectory {
            NSWorkspace.shared.open(info.url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([info.url])
        }
    }

    private func revealPathInFinder(_ url: URL) {
        if let info = resolvedPathInfo, info.url == url {
            openResolvedPath(info)
            return
        }
        containerView.focusSearch(clear: true)
        hidePanel()
        pathProbeQueue.async {
            let info = Self.resolveLocalPathInfo(from: url.path)
            DispatchQueue.main.async {
                if let info, info.openAsDirectory {
                    NSWorkspace.shared.open(info.url)
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }
    }

    private func filteredAndSortedApps() -> [AppItem] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.looksLikeLocalPath(trimmedQuery) {
            guard resolvedPathQuery == trimmedQuery, let info = resolvedPathInfo else {
                return []
            }
            let url = info.url
            let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
            return [
                AppItem(
                    id: Self.pathResultPrefix + url.path,
                    url: url,
                    name: name,
                    englishName: name,
                    bundleID: nil,
                    pinyinFull: "",
                    pinyinInitials: ""
                )
            ]
        }
        let source = trimmedQuery.isEmpty ? allApps : rawApps
        var list = source.filter { item in
            if !settings.showHiddenApps && layout.hiddenAppIDs.contains(item.id) {
                return false
            }
            if !trimmedQuery.isEmpty {
                return PinyinMatcher.matches(query: trimmedQuery, item: item)
            }
            return true
        }

        switch settings.sortMode {
        case .name:
            list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .custom:
            list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if let order = layout.appOrder, !order.isEmpty {
                let dict = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
                var ordered = order.filter { dict[$0] != nil }
                let seen = Set(ordered)
                ordered += list.filter { !seen.contains($0.id) }.map(\.id)
                list = ordered.compactMap { dict[$0] }
            }
        case .frequency:
            list.sort { a, b in
                let ca = layout.launchCounts[a.id] ?? 0
                let cb = layout.launchCounts[b.id] ?? 0
                if ca != cb { return ca > cb }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }
        return list
    }

    private func refreshGrid(resetPage: Bool) {
        let isPath = Self.looksLikeLocalPath(searchQuery)
        let emptyMsg: String
        if isPath {
            emptyMsg = isProbingPath ? "正在检查路径…" : "未找到该路径"
        } else {
            emptyMsg = "没有找到匹配的应用"
        }
        // 全屏透出壁纸、窗口模式为深色毛玻璃背景，两种模式下图标标签都用白色
        containerView.gridView.update(
            items: filteredAndSortedApps(),
            hiddenIDs: layout.hiddenAppIDs,
            columns: settings.columns,
            rows: settings.rows,
            iconSize: CGFloat(settings.iconSize),
            useLightLabel: true,
            resetPage: resetPage,
            emptyMessage: emptyMsg
        )
    }

    private func applyDisplayModeAppearance() {
        containerView.applyAppearance(isFullScreen: settings.displayMode == .fullScreen, blurWallpaper: settings.blurWallpaper)
        panel.applyFrame(for: settings.displayMode)
        refreshGrid(resetPage: false)
        updatePresentationOptions()
    }

    /// 全屏模式下自动隐藏菜单栏（程序坞因面板层级更低而始终悬浮其上），对齐参考 LaunchOS
    private func updatePresentationOptions() {
        if isPanelVisible && settings.displayMode == .fullScreen {
            NSApp.presentationOptions = [.autoHideMenuBar]
        } else {
            NSApp.presentationOptions = []
        }
    }

    // MARK: - 主菜单（••• 按钮 / 右键空白处）

    private func buildMainMenu() -> NSMenu {
        let menu = NSMenu()

        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let modeTitle = settings.displayMode == .window ? "切换到全屏模式" : "切换到窗口模式"
        let modeItem = NSMenuItem(title: modeTitle, action: #selector(toggleDisplayMode), keyEquivalent: "")
        modeItem.target = self
        menu.addItem(modeItem)

        let refreshItem = NSMenuItem(title: "刷新应用列表", action: #selector(handleRefreshApps), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let aboutItem = NSMenuItem(title: "关于 BenLaunch", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        aboutItem.target = NSApp
        menu.addItem(aboutItem)

        let updateItem = NSMenuItem(title: "检查更新…", action: #selector(handleCheckForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        let quitItem = NSMenuItem(title: "退出 BenLaunch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.target = NSApp
        menu.addItem(quitItem)

        return menu
    }

    private func presentMainMenu(at anchor: NSRect) {
        guard let content = panel.contentView else { return }
        let menu = buildMainMenu()
        let point = NSPoint(x: anchor.midX - 40, y: max(4, anchor.minY - 6))
        menu.popUp(positioning: nil, at: point, in: content)
    }

    @objc func togglePanel() {
        if isPanelVisible && panel.isVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    func showPanel() {
        // 启动台是设置面板的宿主，启动或切换时重新读取当前持久化设置。
        settings = PersistenceStore.shared.loadSettings()
        updateStatusItem()

        // 即时剔除已被卸载/移入废纸篓的应用，避免残留死图标
        let fm = FileManager.default
        let existing = rawApps.filter { fm.fileExists(atPath: $0.path) }
        if existing.count != rawApps.count {
            rawApps = existing
            allApps = buildGridItems(from: existing)
            PersistenceStore.shared.saveAppsCache(existing)
        }

        panel.applyFrame(for: settings.displayMode)
        containerView.applyAppearance(isFullScreen: settings.displayMode == .fullScreen, blurWallpaper: settings.blurWallpaper)
        refreshGrid(resetPage: false)

        panel.alphaValue = 0
        if let rootLayer = containerView.layer {
            let b = containerView.bounds
            rootLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            rootLayer.position = CGPoint(x: b.midX, y: b.midY)
            let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
            scaleAnim.fromValue = settings.displayMode == .fullScreen ? 1.03 : 0.95
            scaleAnim.toValue = 1.0
            scaleAnim.duration = 0.22
            scaleAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 1.0, 0.32, 1.0)
            rootLayer.transform = CATransform3DIdentity
            rootLayer.add(scaleAnim, forKey: "openScale")
        }

        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if currentFolder == nil {
            containerView.focusSearch(clear: false)
        }
        isPanelVisible = true
        updatePresentationOptions()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 1.0, 0.32, 1.0)
            panel.animator().alphaValue = 1.0
        }
    }

    func hidePanel() {
        containerView.cancelManualDrag()
        draggingOutOfFolderID = nil
        guard isPanelVisible else { return }
        isPanelVisible = false

        // 让另一实例重新读取配置，避免退出时用旧值覆盖新设置。
        PersistenceStore.shared.saveSettings(settings)

        if let rootLayer = containerView.layer {
            let b = containerView.bounds
            rootLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            rootLayer.position = CGPoint(x: b.midX, y: b.midY)
            let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
            scaleAnim.fromValue = 1.0
            scaleAnim.toValue = settings.displayMode == .fullScreen ? 1.02 : 0.96
            scaleAnim.duration = 0.14
            scaleAnim.timingFunction = CAMediaTimingFunction(name: .easeIn)
            rootLayer.add(scaleAnim, forKey: "closeScale")
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            guard let self = self, !self.isPanelVisible else { return }
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1.0
            self.containerView.layer?.transform = CATransform3DIdentity
            self.updatePresentationOptions()
        })
    }

    private func hasVisibleAuxiliaryWindow() -> Bool {
        if NSApp.modalWindow != nil || panel.attachedSheet != nil {
            return true
        }
        if let sw = settingsController?.window, sw.isVisible {
            return true
        }
        let statusWin = statusItem?.button?.window
        return NSApp.windows.contains { win in
            guard win !== panel, win !== statusWin, win.isVisible else { return false }
            let cls = NSStringFromClass(type(of: win))
            if cls.contains("NSStatusBar") || cls.contains("MenuBar") { return false }
            return true
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) === panel else { return }
        if NSApp.isActive && hasVisibleAuxiliaryWindow() {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isPanelVisible else { return }
            if self.panel.isKeyWindow { return }
            if NSApp.isActive && self.hasVisibleAuxiliaryWindow() {
                return
            }
            self.hidePanel()
        }
    }

    private func launchApp(_ item: AppItem) {
        if item.isFolder {
            openFolder(item)
            return
        }
        if item.id.hasPrefix(Self.pathResultPrefix) {
            revealPathInFinder(item.url)
            return
        }
        if currentFolder != nil { closeFolder(animated: false) }
        layout.launchCounts[item.id, default: 0] += 1
        PersistenceStore.shared.saveLayout(layout)
        hidePanel()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: item.url, configuration: config, completionHandler: nil)
    }

    /// 打开文件夹全屏视图
    private func openFolder(_ folder: AppItem, animated: Bool = true) {
        currentFolder = folder
        let visible = (folder.folderItems ?? []).filter {
            settings.showHiddenApps || !layout.hiddenAppIDs.contains($0.id)
        }
        let shown = AppItem(
            id: folder.id,
            url: folder.url,
            name: folder.name,
            englishName: folder.englishName,
            bundleID: folder.bundleID,
            pinyinFull: folder.pinyinFull,
            pinyinInitials: folder.pinyinInitials,
            folderItems: visible
        )
        containerView.enterFolderMode(shown, animated: animated)
    }

    private func closeFolder(animated: Bool = true) {
        currentFolder = nil
        containerView.exitFolderMode(animated: animated)
        if isPanelVisible && draggingOutOfFolderID == nil {
            containerView.focusSearch(clear: false)
        }
    }

    /// 将应用固定到 macOS 程序坞（若已存在则不重复添加）
    private func addAppToDock(_ item: AppItem) {
        guard !item.isFolder, !item.id.hasPrefix(Self.pathResultPrefix) else { return }
        let appURL = item.url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: appURL.path) else { return }

        DispatchQueue.global(qos: .userInitiated).async {
            let targetPath = appURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            if let existing = CFPreferencesCopyAppValue("persistent-apps" as CFString, "com.apple.dock" as CFString) as? [[String: Any]] {
                let alreadyInDock = existing.contains { entry in
                    guard let tileData = entry["tile-data"] as? [String: Any],
                          let fileData = tileData["file-data"] as? [String: Any],
                          let rawURL = fileData["_CFURLString"] as? String else { return false }
                    let path = (URL(string: rawURL)?.path ?? rawURL)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        .lowercased()
                    return path == targetPath
                }
                if alreadyInDock { return }
            }

            let urlString = appURL.absoluteString.hasSuffix("/") ? appURL.absoluteString : (appURL.absoluteString + "/")
            let escaped = urlString
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "'", with: "&apos;")
            let tileDictXML = "<dict><key>tile-data</key><dict><key>file-data</key><dict><key>_CFURLString</key><string>\(escaped)</string><key>_CFURLStringType</key><integer>15</integer></dict></dict></dict>"

            let addProc = Process()
            addProc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
            addProc.arguments = ["write", "com.apple.dock", "persistent-apps", "-array-add", tileDictXML]
            try? addProc.run()
            addProc.waitUntilExit()
            guard addProc.terminationStatus == 0 else { return }

            let killProc = Process()
            killProc.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            killProc.arguments = ["Dock"]
            try? killProc.run()
            killProc.waitUntilExit()
        }
    }

    private func toggleHidden(_ item: AppItem) {
        guard !item.id.hasPrefix(Self.pathResultPrefix) else { return }
        if layout.hiddenAppIDs.contains(item.id) {
            layout.hiddenAppIDs.remove(item.id)
        } else {
            layout.hiddenAppIDs.insert(item.id)
        }
        PersistenceStore.shared.saveLayout(layout)
        refreshGrid(resetPage: false)
        if let folder = currentFolder,
           let latest = allApps.first(where: { $0.isFolder && $0.id == folder.id }) {
            openFolder(latest)
        }
    }

    @objc private func toggleDisplayMode() {
        settings.displayMode = (settings.displayMode == .window) ? .fullScreen : .window
        PersistenceStore.shared.saveSettings(settings)
        settingsController?.update(settings: settings)
        applyDisplayModeAppearance()
        if isPanelVisible {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func handleRefreshApps() {
        AppScanner.shared.clearMemoryIconCache()
        FolderIconRenderer.clearCache()
        reloadApps(resetPage: false, forceRefresh: true)
    }

    @objc private func handleCheckForUpdates() {
        UpdateChecker.shared.check(interactive: true)
    }

    @objc private func openSettings() {
        if settingsController == nil {
            let controller = SettingsWindowController(settings: settings)
            controller.onSettingsChanged = { [weak self] updated in
                guard let self = self else { return }
                let hotKeyChanged = updated.enableVgnMacroHotKeys != self.settings.enableVgnMacroHotKeys
                    || updated.hotKeyCode != self.settings.hotKeyCode
                    || updated.hotKeyModifiers != self.settings.hotKeyModifiers
                self.settings = updated
                PersistenceStore.shared.saveSettings(updated)
                self.updateStatusItem()
                TrackpadGestureManager.shared.setEnabled(updated.enableTrackpadPinch)
                if hotKeyChanged {
                    self.registerHotKey()
                }
                self.applyDisplayModeAppearance()
            }
            controller.onResetHidden = { [weak self] in
                guard let self = self else { return }
                self.layout.hiddenAppIDs.removeAll()
                PersistenceStore.shared.saveLayout(self.layout)
                self.refreshGrid(resetPage: false)
            }
            settingsController = controller
        } else {
            settingsController?.update(settings: settings)
        }
        settingsController?.showWindow(nil)
        settingsController?.window?.makeKeyAndOrderFront(nil)
        // 全屏面板层级较高，设置窗口需悬浮其上才可见
        settingsController?.window?.level = NSWindow.Level(rawValue: panel.level.rawValue + 2)
        NSApp.activate(ignoringOtherApps: true)
    }
}
