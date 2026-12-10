import Foundation
import AppKit

final class Actions {
    private var hiddenByUs: [NSRunningApplication] = []
    private let cover = CoverManager()
    private(set) var active = false

    /// 执行配置里的动作，返回执行了哪些（写进记录）
    @discardableResult
    func perform(_ cfg: Config) -> [String] {
        var done: [String] = []
        active = true
        if !cfg.hideBundleIDs.isEmpty {
            let ids = Set(cfg.hideBundleIDs)
            for app in NSWorkspace.shared.runningApplications
            where ids.contains(app.bundleIdentifier ?? "") && !app.isHidden {
                if app.hide() {
                    hiddenByUs.append(app)
                    done.append("隐藏 " + (app.localizedName ?? app.bundleIdentifier ?? "?"))
                }
            }
        }
        if !cfg.coverBundleIDs.isEmpty {
            cover.start(bundleIDs: Set(cfg.coverBundleIDs), style: cfg.coverStyle, tint: cfg.coverTint)
            done.append("遮挡 \(cfg.coverBundleIDs.count) 个应用")
        }
        if cfg.actLock {
            Actions.lockScreen()
            done.append("锁屏")
        }
        return done
    }

    /// 人走了：撤掉遮挡、恢复被我们隐藏的应用（锁屏不恢复）
    func restore() {
        cover.stop()
        for app in hiddenByUs where !app.isTerminated { app.unhide() }
        hiddenByUs.removeAll()
        active = false
    }

    static func lockScreen() {
        let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        if let h = dlopen(path, RTLD_NOW), let sym = dlsym(h, "SACLockScreenImmediate") {
            typealias Fn = @convention(c) () -> Int32
            _ = unsafeBitCast(sym, to: Fn.self)()
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["displaysleepnow"]
        try? p.run()
    }
}

// MARK: - 窗口遮挡：在目标应用的每个窗口上方盖一层毛玻璃/纯色窗口，跟随移动

final class CoverManager {
    private var windows: [CGWindowID: NSWindow] = [:]
    private var timer: Timer?
    private var bundleIDs: Set<String> = []
    private var style: CoverStyle = .blur
    private var tint = 0.35

    func start(bundleIDs: Set<String>, style: CoverStyle, tint: Double) {
        self.bundleIDs = bundleIDs
        self.style = style
        self.tint = tint
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        for w in windows.values { w.orderOut(nil) }
        windows.removeAll()
    }

    private func refresh() {
        let pids = Set(NSWorkspace.shared.runningApplications
            .filter { bundleIDs.contains($0.bundleIdentifier ?? "") }
            .map { $0.processIdentifier })
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return }
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        var seen = Set<CGWindowID>()
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let num = info[kCGWindowNumber as String] as? CGWindowID,
                  let bd = info[kCGWindowBounds as String] as? NSDictionary,
                  let b = CGRect(dictionaryRepresentation: bd as CFDictionary),
                  b.width > 40, b.height > 40 else { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
            seen.insert(num)
            let frame = NSRect(x: b.minX, y: primaryH - b.maxY, width: b.width, height: b.height)
            let w = windows[num] ?? makeWindow()
            windows[num] = w
            if w.frame != frame { w.setFrame(frame, display: true) }
            if !w.isVisible { w.orderFrontRegardless() }
        }
        for (k, w) in windows where !seen.contains(k) {
            w.orderOut(nil)
            windows[k] = nil
        }
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .floating
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let root: NSView
        switch style {
        case .blur:
            let v = NSVisualEffectView()
            v.material = .fullScreenUI
            v.blendingMode = .behindWindow
            v.state = .active
            let t = NSView()
            t.wantsLayer = true
            t.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(tint).cgColor
            t.autoresizingMask = [.width, .height]
            v.addSubview(t)
            root = v
        case .solid:
            let v = NSView()
            v.wantsLayer = true
            v.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            root = v
        }
        w.contentView = root
        if let sub = root.subviews.first { sub.frame = root.bounds }
        return w
    }
}
