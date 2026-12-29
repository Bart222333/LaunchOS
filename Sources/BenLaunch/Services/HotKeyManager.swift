import AppKit
import Carbon
import CoreGraphics
import Foundation

/// 全局快捷键管理器（Carbon RegisterEventHotKey 主路径 + CGEventTap 兜底）
final class HotKeyManager {
    static let shared = HotKeyManager()

    private var hotKeyRef: EventHotKeyRef?
    private var macroHotKeyRefs: [EventHotKeyRef] = []
    private var eventHandlerRef: EventHandlerRef?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRetryCount = 0
    private var registeredKeyCode: UInt32 = 118
    private var registeredModifiers: UInt32 = 0
    private var onTrigger: (() -> Void)?

    private init() {}

    func register(keyCode: UInt32, modifiers: UInt32, enableMacroHotKeys: Bool = false, action: @escaping () -> Void) {
        unregister()
        self.registeredKeyCode = keyCode
        self.registeredModifiers = modifiers
        self.tapRetryCount = 0
        self.onTrigger = action

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, _ in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            if status == noErr && (hotKeyID.id == 1 || hotKeyID.id == 2 || hotKeyID.id == 3) {
                HotKeyManager.fire()
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: OSType(0x4C4F5331), id: 1) // 'LOS1'
        RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        // 可选注册外接键盘板载宏快捷键 ⌃⌥⇧L 与 ⌃⌘⇧L（兼容 Mac 层 Alt/Win 互换；默认关闭避免占用他人系统热键）
        if enableMacroHotKeys {
            let macroID1 = EventHotKeyID(signature: OSType(0x4C4F5331), id: 2)
            var macroRef1: EventHotKeyRef?
            if RegisterEventHotKey(37, UInt32(controlKey | optionKey | shiftKey), macroID1, GetApplicationEventTarget(), 0, &macroRef1) == noErr,
               let ref1 = macroRef1 {
                macroHotKeyRefs.append(ref1)
            }
            let macroID2 = EventHotKeyID(signature: OSType(0x4C4F5331), id: 3)
            var macroRef2: EventHotKeyRef?
            if RegisterEventHotKey(37, UInt32(controlKey | cmdKey | shiftKey), macroID2, GetApplicationEventTarget(), 0, &macroRef2) == noErr,
               let ref2 = macroRef2 {
                macroHotKeyRefs.append(ref2)
            }
        }

        installEventTap()
    }

    /// 兜底：Carbon 热键在部分系统上不分发时，用事件监听层捕获已配置的快捷键，
    /// 并在媒体键模式（fnState=0）下同时兼容 Apple 键盘单独按 F4（Launchpad 131 / Spotlight 177）
    private func installEventTap() {
        let sysDefinedRaw = UInt32(14) // NX_SYSDEFINED
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << sysDefinedRaw)
        let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, _ in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let activeTap = HotKeyManager.shared.eventTap {
                        CGEvent.tapEnable(tap: activeTap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                let mgr = HotKeyManager.shared
                if type == .keyDown {
                    let key = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
                    let matchesConfigured = key == mgr.registeredKeyCode && HotKeyManager.matchesModifiers(event.flags, carbonModifiers: mgr.registeredModifiers)
                    let isMediaF4 = mgr.registeredKeyCode == 118 && mgr.registeredModifiers == 0 && (key == 131 || key == 177)
                    if matchesConfigured || isMediaF4 {
                        HotKeyManager.fire()
                    }
                } else if type.rawValue == 14, mgr.registeredKeyCode == 118, mgr.registeredModifiers == 0 {
                    if let nsEvent = NSEvent(cgEvent: event), nsEvent.subtype.rawValue == 8 {
                        let keyCode = (nsEvent.data1 & 0xFFFF0000) >> 16
                        let keyFlags = nsEvent.data1 & 0x0000FFFF
                        let isKeyDown = ((keyFlags & 0xFF00) >> 8) == 0x0A
                        // 160 = Launchpad key on older Apple keyboards
                        if isKeyDown && (keyCode == 160 || keyCode == 131) {
                            HotKeyManager.fire()
                        }
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: nil
        )
        guard let tap else {
            tapRetryCount += 1
            if tapRetryCount < 12 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.installEventTap()
                }
            }
            return
        }
        self.eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private static func matchesModifiers(_ flags: CGEventFlags, carbonModifiers: UInt32) -> Bool {
        let relevant: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        var expected: CGEventFlags = []
        if (carbonModifiers & UInt32(cmdKey)) != 0 { expected.insert(.maskCommand) }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { expected.insert(.maskShift) }
        if (carbonModifiers & UInt32(optionKey)) != 0 { expected.insert(.maskAlternate) }
        if (carbonModifiers & UInt32(controlKey)) != 0 { expected.insert(.maskControl) }
        return flags.intersection(relevant) == expected
    }

    private static var lastFire: TimeInterval = 0

    /// Carbon 与事件监听可能同时分发，做 280ms 去抖避免一次按键触发两次
    static func fire() {
        let now = Date().timeIntervalSince1970
        guard now - lastFire > 0.28 else { return }
        lastFire = now
        DispatchQueue.main.async {
            HotKeyManager.shared.onTrigger?()
        }
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        for ref in macroHotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        macroHotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    deinit {
        unregister()
    }
}
