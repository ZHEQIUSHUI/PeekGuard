import Foundation
import AppKit
import AVFoundation
import Darwin

/// 调度：按间隔取帧 → 分析 → 状态机（空闲 / 可疑 / 已触发）→ 动作和记录
final class Engine {
    let store: Store
    let camera = Camera()
    let analyzer = FaceAnalyzer()
    let actions = Actions()
    let office = OfficeMonitor()

    private let work = DispatchQueue(label: "peekguard.analyze", qos: .utility)
    private var next: DispatchWorkItem?
    private var busy = false
    private var hits = 0
    private var clears = 0
    private var lastObserveRecord = Date.distantPast
    private var screenLocked = false
    private var screensAsleep = false
    private var systemAsleep = false
    var hold = false               // 登记人脸时暂停调度

    private var lastCPU = Engine.cpuSeconds()
    private var lastEnergy = Engine.energyNJ()
    private var lastStatsSave = Date()

    init(store: Store) {
        self.store = store
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.screenLocked = true
            self?.camera.stop()
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.screenLocked = false
            self?.kick()
        }
        let wnc = NSWorkspace.shared.notificationCenter
        wnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = true; self?.camera.stop()
        }
        wnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = false; self?.kick()
        }
        wnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.systemAsleep = true; self?.camera.stop()
        }
        wnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.systemAsleep = false; self?.kick()
        }
        office.onChange = { [weak self] in self?.updateStatusOnly() }
    }

    func start() {
        office.start()
        office.setGeoActive(store.config.officeEnabled && store.config.geoEnabled)
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { _ in DispatchQueue.main.async { self.kick() } }
        }
        kick()
    }

    /// 立刻跑一次（取消已排的）
    func kick() {
        next?.cancel()
        schedule(after: 0.05)
    }

    private func schedule(after sec: Double) {
        next?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.tick() }
        next = item
        DispatchQueue.main.asyncAfter(deadline: .now() + sec, execute: item)
    }

    // MARK: 能否运行

    static func builtinDisplayActive() -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &n) == .success else { return true }
        return ids.prefix(Int(n)).contains { CGDisplayIsBuiltin($0) != 0 }
    }

    private func canRun() -> (Bool, String) {
        let cfg = store.config
        if !cfg.enabled { return (false, "已关闭") }
        if let p = cfg.pauseUntil, p > Date() {
            let f = DateFormatter(); f.dateFormat = Calendar.current.isDateInToday(p) ? "HH:mm" : "M月d日 HH:mm"
            return (false, "暂停到 \(f.string(from: p))")
        }
        if screenLocked { return (false, "屏幕已锁定") }
        if screensAsleep || systemAsleep { return (false, "屏幕已休眠") }
        if !Engine.builtinDisplayActive() { return (false, "内置屏幕没开（合盖）") }
        let st = AVCaptureDevice.authorizationStatus(for: .video)
        if st == .denied || st == .restricted { return (false, "没有摄像头权限（系统设置 → 隐私与安全性 → 摄像头）") }
        if st != .authorized { return (false, "等待摄像头授权") }
        let (inOffice, why) = office.inOffice(cfg)
        if !inOffice { return (false, "不在办公室：\(why)") }
        return (true, "运行中")
    }

    private func updateStatusOnly() {
        office.setGeoActive(store.config.officeEnabled && store.config.geoEnabled)
        let (ok, why) = canRun()
        if !ok { store.status = why } else if !busy { kick() }
    }

    // MARK: 主循环

    private func tick() {
        guard !hold, !busy else { return }
        let cfg = store.config
        let (ok, why) = canRun()
        if !ok {
            store.status = why
            if actions.active && !screenLocked { actions.restore() }
            if store.guardState != .idle && !screenLocked { store.guardState = .idle }
            hits = 0; clears = 0
            camera.stop()
            accountStats(checked: false, ms: 0)
            schedule(after: 5)
            return
        }
        if camera.busyElsewhere {
            store.status = "摄像头正被其他应用使用，暂停检测"
            schedule(after: max(cfg.intervalSec, 5))
            return
        }
        busy = true
        let fast = store.guardState != .idle || store.debugLive
        camera.grab(hd: cfg.hd, keepAlive: fast) { [weak self] frame in
            guard let self else { return }
            guard let frame else {
                self.busy = false
                self.store.status = "取帧失败"
                self.schedule(after: cfg.intervalSec)
                return
            }
            let people = self.store.people
            self.work.async {
                let a = self.analyzer.analyze(frame, cfg: cfg, people: people)
                DispatchQueue.main.async {
                    self.busy = false
                    self.handle(a, frame: frame, cfg: cfg)
                }
            }
        }
    }

    private func handle(_ a: Analysis, frame: Frame, cfg: Config) {
        store.debug = DebugSnapshot(frame: frame, analysis: a)
        accountStats(checked: true, ms: a.ms)
        if let err = analyzer.modelError { store.status = err } else { store.status = "运行中" }

        // 刚被关掉/暂停的话这一帧不处理
        guard canRun().0 else { kick(); return }

        if a.threat {
            clears = 0
            hits += 1
            if store.guardState != .triggered {
                if hits >= max(1, cfg.confirmHits) {
                    store.guardState = .triggered
                    let done = actions.perform(cfg)
                    store.updateToday { $0.triggers += 1 }
                    saveRecord(kind: "trigger", frame: frame, analysis: a, actions: done)
                } else {
                    store.guardState = .suspect
                }
            }
        } else {
            hits = 0
            if store.guardState == .triggered {
                clears += 1
                if clears >= max(1, cfg.restoreAfterClear) {
                    actions.restore()
                    store.guardState = .idle
                    clears = 0
                }
            } else {
                store.guardState = .idle
            }
            let observed = a.faces.contains { $0.cls == .unknownIgnored }
            if observed, cfg.recordObservations, Date().timeIntervalSince(lastObserveRecord) > 60 {
                lastObserveRecord = Date()
                saveRecord(kind: "observe", frame: frame, analysis: a, actions: [])
            }
        }
        let fast = store.guardState != .idle || store.debugLive
        schedule(after: fast ? cfg.fastIntervalSec : cfg.intervalSec)
    }

    /// 手动检测一次，只显示结果，不触发动作（关闭状态下也能用来调参数）
    func manualCheck(done: @escaping () -> Void) {
        guard Camera.authorized, !busy, !hold else { done(); return }
        hold = true
        let cfg = store.config
        camera.grab(hd: cfg.hd, keepAlive: false) { [weak self] frame in
            guard let self else { return }
            guard let frame else { self.hold = false; done(); return }
            let people = self.store.people
            self.work.async {
                let a = self.analyzer.analyze(frame, cfg: cfg, people: people)
                DispatchQueue.main.async {
                    self.store.debug = DebugSnapshot(frame: frame, analysis: a)
                    self.hold = false
                    done()
                    self.kick()
                }
            }
        }
    }

    // MARK: 登记本人

    func enrollOwner(progress: @escaping (String) -> Void) {
        guard Camera.authorized else { progress("没有摄像头权限"); return }
        guard analyzer.modelError == nil else { progress(analyzer.modelError!); return }
        hold = true
        next?.cancel()
        let ownerID = store.ensureOwner()
        var got = 0, tries = 0
        func finish() {
            camera.stop()
            hold = false
            progress(got > 0 ? "已登记本人 \(got) 个样本" : "没拍到正脸，请正对摄像头重试")
            kick()
        }
        func step() {
            tries += 1
            progress("正在登记本人… 第 \(tries) 张（已采到 \(got) 个）")
            camera.grab(hd: true, keepAlive: true) { [weak self] frame in
                guard let self else { return }
                guard let frame else { finish(); return }
                self.work.async {
                    let f = self.analyzer.embedLargest(frame)
                    DispatchQueue.main.async {
                        if let f, let e = f.embedding {
                            self.store.addSample(to: ownerID, emb: e, thumbPNG: f.aligned.flatMap(Img.png))
                            got += 1
                        }
                        if got >= 5 || tries >= 12 { finish() }
                        else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { step() } }
                    }
                }
            }
        }
        busy ? DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { step() } : step()
    }

    /// 从图片文件登记到某人
    func enrollFromFile(_ url: URL, person: UUID) -> String {
        guard let cg = Img.load(url), let frame = Frame(cgImage: cg) else { return "读不了这张图" }
        guard let f = analyzer.embedLargest(frame, maxYaw: 45), let e = f.embedding else { return "图里没找到清楚的正脸" }
        store.addSample(to: person, emb: e, thumbPNG: f.aligned.flatMap(Img.png))
        return "已添加"
    }

    // MARK: 记录

    private func saveRecord(kind: String, frame: Frame, analysis a: Analysis, actions: [String]) {
        var rec = Record(kind: kind, actions: actions, image: "frame.jpg", faces: [])
        let dir = rec.dir
        var faceImgs: [(String, CGImage)] = []
        for (i, f) in a.faces.enumerated() where f.cls != .main && f.cls != .tooSmall {
            let name = "face\(i).png"
            var img = f.aligned
            if img == nil, let cg = frame.cgImage { img = Img.crop(cg, normRect: f.box) }
            if let img { faceImgs.append((name, img)) }
            rec.faces.append(FaceRecord(crop: name, emb: f.embedding, personID: f.personID, name: f.name,
                                        cls: f.cls.label, sim: f.sim, yaw: f.yaw, pitch: f.pitch))
        }
        let full = frame.cgImage
        store.records.insert(rec, at: 0)
        let r = rec
        work.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let full, let d = Img.jpeg(Img.scaled(full, maxSide: 1280)) {
                try? d.write(to: dir.appendingPathComponent("frame.jpg"))
            }
            for (n, img) in faceImgs {
                if let d = Img.png(img) { try? d.write(to: dir.appendingPathComponent(n)) }
            }
            if let d = try? JSONEncoder().encode(r) { try? d.write(to: dir.appendingPathComponent("meta.json")) }
        }
    }

    // MARK: 统计

    static func cpuSeconds() -> Double {
        var r = rusage()
        getrusage(RUSAGE_SELF, &r)
        return Double(r.ru_utime.tv_sec) + Double(r.ru_utime.tv_usec) / 1e6
            + Double(r.ru_stime.tv_sec) + Double(r.ru_stime.tv_usec) / 1e6
    }

    /// 进程累计能耗（纳焦），与活动监视器"能耗"同源；取不到返回 nil
    static func energyNJ() -> Double? {
        var info = rusage_info_v6()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: Optional<rusage_info_t>.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        return rc == 0 ? Double(info.ri_energy_nj) : nil
    }

    private func accountStats(checked: Bool, ms: Double) {
        let cpu = Engine.cpuSeconds()
        let en = Engine.energyNJ()
        let cam = camera.takeOnSeconds()
        let dCPU = max(0, cpu - lastCPU)
        var dJ = 0.0
        if let en, let le = lastEnergy { dJ = max(0, en - le) / 1e9 }
        lastCPU = cpu
        lastEnergy = en
        store.updateToday {
            if checked { $0.checks += 1; $0.analyzeMs += ms }
            $0.cameraSec += cam
            $0.cpuSec += dCPU
            $0.energyJ += dJ
        }
        if Date().timeIntervalSince(lastStatsSave) > 60 {
            lastStatsSave = Date()
            store.saveStats()
        }
    }
}
