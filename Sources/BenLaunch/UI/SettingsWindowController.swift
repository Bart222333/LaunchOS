import AppKit
import ServiceManagement

/// 精简原生设置窗口（使用系统控件，跟随浅色/深色外观）
final class SettingsWindowController: NSWindowController {
    var onSettingsChanged: ((LaunchSettings) -> Void)?
    var onResetHidden: (() -> Void)?

    private var settings: LaunchSettings
    private let modeControl = NSSegmentedControl(labels: ["窗口模式", "全屏模式"], trackingMode: .selectOne, target: nil, action: nil)
    private let colsPopUp = NSPopUpButton()
    private let rowsPopUp = NSPopUpButton()
    private let iconSlider = NSSlider(value: 76, minValue: 52, maxValue: 160, target: nil, action: nil)
    private let iconValueLabel = NSTextField(labelWithString: "120 pt")
    private let sortPopUp = NSPopUpButton()
    private let menuBarCheck = NSButton(checkboxWithTitle: "显示菜单栏图标", target: nil, action: nil)
    private let preventDismissCheck = NSButton(checkboxWithTitle: "防止点击空白处关闭", target: nil, action: nil)
    private let showHiddenCheck = NSButton(checkboxWithTitle: "显示已隐藏的应用", target: nil, action: nil)
    private let blurWallpaperCheck = NSButton(checkboxWithTitle: "模糊壁纸（全屏模式）", target: nil, action: nil)
    private let trackpadPinchCheck = NSButton(checkboxWithTitle: "触控板捏合手势（退出文件夹 / 收起）", target: nil, action: nil)
    private let launchAtLoginCheck = NSButton(checkboxWithTitle: "登录时自动启动", target: nil, action: nil)
    private let vgnMacroCheck = NSButton(checkboxWithTitle: "兼容外接键盘宏热键（⌃⌥⇧L / ⌃⌘⇧L）", target: nil, action: nil)

    init(settings: LaunchSettings) {
        self.settings = settings
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 460),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "BenLaunch 设置"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        buildUI()
        syncFromSettings()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(settings: LaunchSettings) {
        self.settings = settings
        syncFromSettings()
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let grid = NSGridView(views: [])
        grid.rowSpacing = 14
        grid.columnSpacing = 14
        grid.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(grid)

        modeControl.target = self
        modeControl.action = #selector(handleModeChanged)
        grid.addRow(with: [makeLabel("显示模式"), modeControl])

        for c in 5...10 { colsPopUp.addItem(withTitle: "\(c) 列") }
        colsPopUp.target = self
        colsPopUp.action = #selector(handleGridChanged)

        for r in 4...7 { rowsPopUp.addItem(withTitle: "\(r) 行") }
        rowsPopUp.target = self
        rowsPopUp.action = #selector(handleGridChanged)

        let gridStack = NSStackView(views: [colsPopUp, rowsPopUp])
        gridStack.spacing = 10
        grid.addRow(with: [makeLabel("网格布局"), gridStack])

        iconSlider.target = self
        iconSlider.action = #selector(handleIconSliderChanged)
        iconSlider.isContinuous = true
        iconValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        iconValueLabel.textColor = .secondaryLabelColor
        let sliderStack = NSStackView(views: [iconSlider, iconValueLabel])
        sliderStack.spacing = 10
        iconSlider.widthAnchor.constraint(equalToConstant: 180).isActive = true
        grid.addRow(with: [makeLabel("图标大小"), sliderStack])

        for mode in SortMode.allCases {
            sortPopUp.addItem(withTitle: mode.title)
        }
        sortPopUp.target = self
        sortPopUp.action = #selector(handleSortChanged)
        grid.addRow(with: [makeLabel("排序方式"), sortPopUp])

        menuBarCheck.target = self
        menuBarCheck.action = #selector(handleTogglesChanged)
        grid.addRow(with: [makeLabel("入口"), menuBarCheck])

        preventDismissCheck.target = self
        preventDismissCheck.action = #selector(handleTogglesChanged)
        grid.addRow(with: [NSGridCell.emptyContentView, preventDismissCheck])

        showHiddenCheck.target = self
        showHiddenCheck.action = #selector(handleTogglesChanged)
        grid.addRow(with: [NSGridCell.emptyContentView, showHiddenCheck])

        blurWallpaperCheck.target = self
        blurWallpaperCheck.action = #selector(handleTogglesChanged)
        grid.addRow(with: [NSGridCell.emptyContentView, blurWallpaperCheck])

        trackpadPinchCheck.target = self
        trackpadPinchCheck.action = #selector(handleTogglesChanged)
        grid.addRow(with: [NSGridCell.emptyContentView, trackpadPinchCheck])

        launchAtLoginCheck.target = self
        launchAtLoginCheck.action = #selector(handleLaunchAtLoginChanged)
        grid.addRow(with: [NSGridCell.emptyContentView, launchAtLoginCheck])

        vgnMacroCheck.target = self
        vgnMacroCheck.action = #selector(handleTogglesChanged)
        grid.addRow(with: [NSGridCell.emptyContentView, vgnMacroCheck])

        let hintLabel = NSTextField(labelWithString: "v\(UpdateChecker.shared.currentVersion)  ·  快捷键：F4 唤起 / 收起  ·  数据目录：Application Support/local.bart222.BenLaunch")
        hintLabel.font = NSFont.systemFont(ofSize: 11)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingMiddle
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(hintLabel)

        let resetHiddenButton = NSButton(title: "恢复全部已隐藏应用", target: self, action: #selector(handleResetHidden))
        resetHiddenButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(resetHiddenButton)

        let checkUpdateButton = NSButton(title: "检查更新…", target: self, action: #selector(handleCheckForUpdates))
        checkUpdateButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(checkUpdateButton)

        grid.column(at: 0).xPlacement = .trailing

        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),

            resetHiddenButton.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            resetHiddenButton.bottomAnchor.constraint(equalTo: hintLabel.topAnchor, constant: -14),

            checkUpdateButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            checkUpdateButton.centerYAnchor.constraint(equalTo: resetHiddenButton.centerYAnchor),

            hintLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            hintLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            hintLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
        ])
    }

    private func makeLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        return label
    }

    private func syncFromSettings() {
        modeControl.selectedSegment = settings.displayMode == .window ? 0 : 1
        colsPopUp.selectItem(at: max(0, min(5, settings.columns - 5)))
        rowsPopUp.selectItem(at: max(0, min(3, settings.rows - 4)))
        iconSlider.doubleValue = settings.iconSize
        iconValueLabel.stringValue = "\(Int(settings.iconSize.rounded())) pt"
        if let idx = SortMode.allCases.firstIndex(of: settings.sortMode) {
            sortPopUp.selectItem(at: idx)
        }
        menuBarCheck.state = settings.showMenuBarIcon ? .on : .off
        preventDismissCheck.state = settings.preventClickEmptyDismiss ? .on : .off
        showHiddenCheck.state = settings.showHiddenApps ? .on : .off
        blurWallpaperCheck.state = settings.blurWallpaper ? .on : .off
        trackpadPinchCheck.state = settings.enableTrackpadPinch ? .on : .off
        launchAtLoginCheck.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        vgnMacroCheck.state = settings.enableVgnMacroHotKeys ? .on : .off
    }

    @objc private func handleModeChanged() {
        settings.displayMode = modeControl.selectedSegment == 0 ? .window : .fullScreen
        onSettingsChanged?(settings)
    }

    @objc private func handleGridChanged() {
        settings.columns = colsPopUp.indexOfSelectedItem + 5
        settings.rows = rowsPopUp.indexOfSelectedItem + 4
        onSettingsChanged?(settings)
    }

    @objc private func handleIconSliderChanged() {
        let rounded = iconSlider.doubleValue.rounded()
        iconValueLabel.stringValue = "\(Int(rounded)) pt"
        // 拖动期间仅实时更新数值，松手时再重排网格，避免在老 Mac/x86 上拖滑块疯狂重建视图卡顿
        if let event = NSApp.currentEvent, event.type == .leftMouseDragged {
            return
        }
        guard settings.iconSize != rounded else { return }
        settings.iconSize = rounded
        onSettingsChanged?(settings)
    }

    @objc private func handleSortChanged() {
        let idx = sortPopUp.indexOfSelectedItem
        if idx >= 0 && idx < SortMode.allCases.count {
            settings.sortMode = SortMode.allCases[idx]
            onSettingsChanged?(settings)
        }
    }

    @objc private func handleTogglesChanged() {
        settings.showMenuBarIcon = menuBarCheck.state == .on
        settings.preventClickEmptyDismiss = preventDismissCheck.state == .on
        settings.showHiddenApps = showHiddenCheck.state == .on
        settings.blurWallpaper = blurWallpaperCheck.state == .on
        settings.enableTrackpadPinch = trackpadPinchCheck.state == .on
        settings.enableVgnMacroHotKeys = vgnMacroCheck.state == .on
        onSettingsChanged?(settings)
    }

    @objc private func handleLaunchAtLoginChanged() {
        let enable = launchAtLoginCheck.state == .on
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginCheck.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        }
    }

    @objc private func handleResetHidden() {
        onResetHidden?()
    }

    @objc private func handleCheckForUpdates() {
        UpdateChecker.shared.check(interactive: true)
    }
}
