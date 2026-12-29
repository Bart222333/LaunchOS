import AppKit

/// 无标题栏毛玻璃启动台窗口（支持窗口模式与全屏模式平滑切换、多显示器鼠标跟随）
final class LaunchPanel: NSPanel {
    var onEscapePressed: (() -> Void)?
    var onArrowPressed: ((Int, Int) -> Void)?
    var onEnterPressed: (() -> Void)?
    var onPrintableKey: ((String) -> Void)?
    var onCommandPaste: (() -> Void)?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
            styleMask: [.borderless, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isMovableByWindowBackground = false
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// 计算当前鼠标所在的屏幕
    static func activeScreen() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    func applyFrame(for mode: DisplayMode, screen: NSScreen = LaunchPanel.activeScreen()) {
        switch mode {
        case .fullScreen:
            // 对齐参考：铺满屏幕但层级低于程序坞（程序坞悬浮其上），
            // 菜单栏通过 NSApp.presentationOptions 自动隐藏。
            hasShadow = false
            level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
            setFrame(screen.frame, display: true)
        case .window:
            hasShadow = true
            level = .floating
            let visible = screen.visibleFrame
            // 参考窗口约 885×681（1920×1080 屏幕），按比例缩放
            let w = min(max(720, visible.width * 0.46), 1120)
            let h = min(max(480, visible.height * 0.66), 820)
            let frame = NSRect(
                x: visible.midX - w / 2,
                y: visible.midY - h / 2,
                width: w,
                height: h
            ).integral
            setFrame(frame, display: true)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
    }

    @objc func paste(_ sender: Any?) {
        onCommandPaste?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v",
           !(firstResponder is NSTextView) {
            onCommandPaste?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Esc
            onEscapePressed?()
        case 36, 76: // Return / Enter
            onEnterPressed?()
        case 123: // Left
            onArrowPressed?(-1, 0)
        case 124: // Right
            onArrowPressed?(1, 0)
        case 125: // Down
            onArrowPressed?(0, 1)
        case 126: // Up
            onArrowPressed?(0, -1)
        default:
            if let chars = event.characters,
               !chars.isEmpty,
               !event.modifierFlags.contains(.command),
               !event.modifierFlags.contains(.control),
               chars.unicodeScalars.allSatisfy({ $0.value >= 32 }) {
                onPrintableKey?(chars)
            } else {
                super.keyDown(with: event)
            }
        }
    }
}
