import AppKit

/// 触控板捏合手势管理器：
/// - 仅在启动台面板打开期间使用本地监听（localMonitor），支持捏合退出文件夹、外扩收起启动台；
/// - 面板隐藏时不注册全局 `.magnify` 监听，彻底杜绝浏览器看图/网页双指缩放时误触唤起启动台。
final class TrackpadGestureManager {
    static let shared = TrackpadGestureManager()

    var onPinchIn: (() -> Void)?   // 捏合（向内收拢）
    var onPinchOut: (() -> Void)?  // 外扩（向外张开）

    private var localMonitor: Any?
    private var accumulatedMagnification: CGFloat = 0
    private var lastTriggerTime: TimeInterval = 0
    private var isEnabled = false

    private init() {}

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if enabled {
            start()
        } else {
            stop()
        }
    }

    private func start() {
        stop()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { [weak self] event in
            self?.handleMagnify(event)
            return event
        }
    }

    private func stop() {
        if let l = localMonitor {
            NSEvent.removeMonitor(l)
            localMonitor = nil
        }
        accumulatedMagnification = 0
    }

    private func handleMagnify(_ event: NSEvent) {
        let now = CACurrentMediaTime()
        if event.phase == .began {
            accumulatedMagnification = 0
        }

        accumulatedMagnification += event.magnification

        if event.phase == .ended || event.phase == .cancelled {
            accumulatedMagnification = 0
            return
        }

        // 防抖：同一次手势只触发一次
        guard now - lastTriggerTime > 0.48 else { return }

        let threshold: CGFloat = 0.22
        if accumulatedMagnification <= -threshold {
            accumulatedMagnification = 0
            lastTriggerTime = now
            DispatchQueue.main.async { [weak self] in
                self?.onPinchIn?()
            }
        } else if accumulatedMagnification >= threshold {
            accumulatedMagnification = 0
            lastTriggerTime = now
            DispatchQueue.main.async { [weak self] in
                self?.onPinchOut?()
            }
        }
    }

    deinit {
        stop()
    }
}
