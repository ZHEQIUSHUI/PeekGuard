import AppKit
import SwiftUI
import Carbon
import Combine
import ServiceManagement

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static var shared: AppController!

    let store = Store.shared
    lazy var engine = Engine(store: store)
    private var statusItem: NSStatusItem!
    private var windows: [String: NSWindow] = [:]
    private var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ n: Notification) {
        AppController.shared = self
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        store.$guardState.combineLatest(store.$status).receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateIcon() }.store(in: &bag)
        store.$config.map { ($0.officeEnabled && $0.geoEnabled, $0.enabled, $0.pauseUntil) }
            .removeDuplicates { $0 == $1 }
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.engine.office.setGeoActive(self.store.config.officeEnabled && self.store.config.geoEnabled)
                self.engine.kick()
            }.store(in: &bag)

        HotKey.register { [weak self] in self?.toggleEnabled() }
        store.purgeOldRecords()
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in self?.store.purgeOldRecords() }
        engine.start()

        if store.owner == nil || store.owner!.samples.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.showSettings(tab: .people) }
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        engine.actions.restore()
        store.saveConfig()
        store.saveStats()
    }

    // MARK: 菜单栏

    func updateIcon() {
        guard let b = statusItem?.button else { return }
        let running = store.status == "运行中"
        let name: String
        switch store.guardState {
        case .triggered: name = "eye.trianglebadge.exclamationmark"
        case .suspect: name = "eye.circle"
        case .idle: name = running ? "eye" : "eye.slash"
        }
        b.image = NSImage(systemSymbolName: name, accessibilityDescription: "PeekGuard")
        b.toolTip = "PeekGuard：\(store.status)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let cfg = store.config
        let st = NSMenuItem(title: "状态：\(store.status)", action: nil, keyEquivalent: "")
        st.isEnabled = false
        menu.addItem(st)
        let t = store.today
        let avg = t.checks > 0 ? t.analyzeMs / Double(t.checks) : 0
        let s = NSMenuItem(title: String(format: "今日：检测 %d 次 · 触发 %d 次 · 摄像头 %.0f 秒 · 平均 %.0f ms",
                                         t.checks, t.triggers, t.cameraSec, avg), action: nil, keyEquivalent: "")
        s.isEnabled = false
        menu.addItem(s)
        menu.addItem(.separator())

        let en = NSMenuItem(title: "启用（⌃⌥⌘P）", action: #selector(toggleEnabled), keyEquivalent: "")
        en.target = self
        en.state = cfg.enabled ? .on : .off
        menu.addItem(en)

        let pause = NSMenuItem(title: "暂停", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (title, min) in [("30 分钟", 30), ("1 小时", 60), ("2 小时", 120), ("到明天", -1)] {
            let it = NSMenuItem(title: title, action: #selector(pauseFor(_:)), keyEquivalent: "")
            it.target = self
            it.tag = min
            sub.addItem(it)
        }
        if let p = cfg.pauseUntil, p > Date() {
            sub.addItem(.separator())
            let it = NSMenuItem(title: "取消暂停", action: #selector(pauseFor(_:)), keyEquivalent: "")
            it.target = self
            it.tag = 0
            sub.addItem(it)
        }
        pause.submenu = sub
        menu.addItem(pause)

        if store.guardState == .triggered {
            let r = NSMenuItem(title: "立即恢复", action: #selector(restoreNow), keyEquivalent: "")
            r.target = self
            menu.addItem(r)
        }
        menu.addItem(.separator())
        add(menu, "检测预览…", #selector(openDebug))
        add(menu, "触发记录…", #selector(openRecords))
        add(menu, "设置…", #selector(openSettings), ",")
        menu.addItem(.separator())
        add(menu, "退出 PeekGuard", #selector(quit), "q")
    }

    private func add(_ m: NSMenu, _ title: String, _ sel: Selector, _ key: String = "") {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        it.target = self
        m.addItem(it)
    }

    @objc func toggleEnabled() {
        store.config.enabled.toggle()
        if store.config.enabled { store.config.pauseUntil = nil }
    }

    @objc func pauseFor(_ sender: NSMenuItem) {
        switch sender.tag {
        case 0: store.config.pauseUntil = nil
        case -1:
            let cal = Calendar.current
            store.config.pauseUntil = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))
        default: store.config.pauseUntil = Date().addingTimeInterval(Double(sender.tag) * 60)
        }
    }

    @objc func restoreNow() {
        engine.actions.restore()
        store.guardState = .idle
    }

    @objc func openDebug() { show("debug", "检测预览", DebugView(store: store), size: NSSize(width: 760, height: 640)) }
    @objc func openRecords() {
        store.reloadRecords()
        show("records", "触发记录", RecordsView(store: store), size: NSSize(width: 900, height: 620))
    }
    @objc func openSettings() { showSettings(tab: .general) }
    @objc func quit() { NSApp.terminate(nil) }

    func showSettings(tab: SettingsTab) {
        SettingsView.initialTab = tab
        show("settings", "PeekGuard 设置", SettingsView(store: store), size: NSSize(width: 720, height: 600), recreate: true)
    }

    func show<V: View>(_ key: String, _ title: String, _ view: V, size: NSSize, recreate: Bool = false) {
        if let w = windows[key], !recreate || w.isVisible {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        w.contentViewController = NSHostingController(rootView: view)
        w.setContentSize(size)
        w.center()
        windows[key] = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: 开机自启

    static var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { newValue ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
            catch { Store.shared.message = "开机自启设置失败：\(error.localizedDescription)" }
        }
    }
}

// MARK: - 全局快捷键 ⌃⌥⌘P

enum HotKey {
    static var handler: (() -> Void)?
    private static var ref: EventHotKeyRef?

    static func register(_ h: @escaping () -> Void) {
        handler = h
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKey.handler?() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x5047_4B59), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(cmdKey | optionKey | controlKey), id,
                            GetApplicationEventTarget(), 0, &ref)
    }
}
