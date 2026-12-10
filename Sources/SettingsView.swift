import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum SettingsTab: Hashable { case general, judge, actions, people, office, stats }

struct SettingsView: View {
    static var initialTab: SettingsTab = .general
    @ObservedObject var store: Store
    @State private var tab: SettingsTab = SettingsView.initialTab

    var body: some View {
        TabView(selection: $tab) {
            GeneralTab(store: store).tabItem { Text("常规") }.tag(SettingsTab.general)
            JudgeTab(store: store).tabItem { Text("判定") }.tag(SettingsTab.judge)
            ActionsTab(store: store).tabItem { Text("动作") }.tag(SettingsTab.actions)
            PeopleTab(store: store).tabItem { Text("人员") }.tag(SettingsTab.people)
            OfficeTab(store: store).tabItem { Text("办公室") }.tag(SettingsTab.office)
            StatsTab(store: store).tabItem { Text("记录与统计") }.tag(SettingsTab.stats)
        }
        .padding(12)
        .frame(minWidth: 680, minHeight: 540)
    }
}

/// 滑块 + 数值
struct NumRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var format = "%.0f"
    var unit = ""
    var help = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Slider(value: $value, in: range, step: step)
                Text(String(format: format, value) + unit).monospacedDigit().frame(width: 64, alignment: .trailing)
            }
            if !help.isEmpty { Text(help).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

extension Binding where Value == Int {
    var asDouble: Binding<Double> {
        Binding<Double>(get: { Double(wrappedValue) }, set: { wrappedValue = Int($0.rounded()) })
    }
}

// MARK: - 常规

struct GeneralTab: View {
    @ObservedObject var store: Store
    @State private var login = AppController.launchAtLogin

    var body: some View {
        Form {
            Section {
                Toggle("启用（全局快捷键 ⌃⌥⌘P 随时开关，分享屏幕前记得关）", isOn: $store.config.enabled)
                Text("当前状态：\(store.status)").foregroundStyle(.secondary)
            }
            Section("检测节奏") {
                NumRow(title: "平时每隔", value: $store.config.intervalSec, range: 1...30, unit: " 秒",
                       help: "每次只开摄像头拍一帧，拍完立即关闭。间隔越长越省电，摄像头灯也闪得越少。")
                NumRow(title: "可疑时每隔", value: $store.config.fastIntervalSec, range: 0.5...3, step: 0.5,
                       format: "%.1f", unit: " 秒", help: "发现可疑人脸后加快检测，确认或人离开后恢复平时间隔。")
                NumRow(title: "连续命中几次才触发", value: $store.config.confirmHits.asDouble, range: 1...5, unit: " 次")
                NumRow(title: "连续几次没人才恢复", value: $store.config.restoreAfterClear.asDouble, range: 1...10, unit: " 次")
                Picker("拍摄分辨率", selection: $store.config.hd) {
                    Text("1280×720（远处的人也能识别）").tag(true)
                    Text("640×480（更省电）").tag(false)
                }
            }
            Section {
                Toggle("登录时自动启动", isOn: $login)
                    .onChange(of: login) { _, v in AppController.launchAtLogin = v }
                if !store.message.isEmpty { Text(store.message).foregroundStyle(.orange) }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 判定

struct JudgeTab: View {
    @ObservedObject var store: Store

    var body: some View {
        Form {
            Section("本人（画面中间的大脸，不触发）") {
                NumRow(title: "人脸高度至少", value: $store.config.selfMinHeight, range: 0.05...0.6, step: 0.01,
                       format: "%.2f", help: "人脸框高度占画面高度的比例。打开「检测预览」可以看到你平时是多少。")
                NumRow(title: "人脸高度至多", value: $store.config.selfMaxHeight, range: 0.3...1, step: 0.01, format: "%.2f")
                NumRow(title: "离画面中心至多", value: $store.config.selfMaxCenterOffset, range: 0.05...0.5, step: 0.01,
                       format: "%.2f", help: "按画面宽度算，0.30 表示左右各 30% 以内。")
            }
            Section("其他人：先看是否在看屏幕，再做识别") {
                NumRow(title: "左右转头不超过", value: $store.config.maxYawDeg, range: 10...60, unit: "°")
                NumRow(title: "抬头低头不超过", value: $store.config.maxPitchDeg, range: 10...60, unit: "°")
                NumRow(title: "人脸高度至少", value: $store.config.minOtherHeight, range: 0.02...0.3, step: 0.01,
                       format: "%.2f", help: "比这更小（离得太远）的人脸不处理。")
                NumRow(title: "识别相似度阈值", value: $store.config.matchThreshold, range: 0.2...0.7, step: 0.01,
                       format: "%.2f", help: "越高越严格。认错人就调高，认不出就调低或多登记几张样本。")
            }
            Section("名单") {
                Picker("没登记过的人", selection: $store.config.unknownPolicy) {
                    Text("触发").tag(UnknownPolicy.trigger)
                    Text("不触发").tag(UnknownPolicy.ignore)
                }
                Text("每个登记的人可以单独设成「触发」或「不触发」（在「人员」页）。只想防几个人：陌生人选「不触发」，把那几个人设为「触发」。谁都防、只放过几个人：陌生人选「触发」，把那几个人设为「不触发」。")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("记录没触发的陌生人脸（方便之后登记）", isOn: $store.config.recordObservations)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 动作

struct ActionsTab: View {
    @ObservedObject var store: Store
    @State private var testing = false

    var body: some View {
        Form {
            Section("触发后") {
                Toggle("锁屏（人走后不自动解锁）", isOn: $store.config.actLock)
            }
            Section("隐藏这些应用（人走后自动恢复）") {
                AppListEditor(ids: $store.config.hideBundleIDs)
            }
            Section("遮挡这些应用的窗口（人走后自动撤掉）") {
                AppListEditor(ids: $store.config.coverBundleIDs)
                Picker("遮挡样式", selection: $store.config.coverStyle) {
                    Text("毛玻璃").tag(CoverStyle.blur)
                    Text("纯色").tag(CoverStyle.solid)
                }
                if store.config.coverStyle == .blur {
                    NumRow(title: "毛玻璃深浅", value: $store.config.coverTint, range: 0...0.9, step: 0.05, format: "%.2f",
                           help: "越大越看不清下面的内容。")
                }
            }
            Section {
                Button(testing ? "测试中…" : "测试：执行一次动作，5 秒后恢复（不含锁屏）") {
                    var cfg = store.config
                    cfg.actLock = false
                    testing = true
                    let a = AppController.shared.engine.actions
                    a.perform(cfg)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                        if store.guardState != .triggered { a.restore() }
                        testing = false
                    }
                }.disabled(testing)
            }
        }
        .formStyle(.grouped)
    }
}

struct AppListEditor: View {
    @Binding var ids: [String]

    var body: some View {
        ForEach(ids, id: \.self) { id in
            HStack {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
                    Text(FileManager.default.displayName(atPath: url.path))
                } else {
                    Text(id)
                }
                Spacer()
                Button("移除") { ids.removeAll { $0 == id } }
            }
        }
        HStack {
            Menu("从运行中的应用添加") {
                ForEach(runningApps(), id: \.0) { item in
                    Button(item.1) { if !ids.contains(item.0) { ids.append(item.0) } }
                }
            }
            Button("选择应用…") {
                let p = NSOpenPanel()
                p.allowedContentTypes = [.application]
                p.directoryURL = URL(fileURLWithPath: "/Applications")
                if p.runModal() == .OK, let u = p.url, let id = Bundle(url: u)?.bundleIdentifier, !ids.contains(id) {
                    ids.append(id)
                }
            }
        }
    }

    private func runningApps() -> [(String, String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap { a in a.bundleIdentifier.map { ($0, a.localizedName ?? $0) } }
            .sorted { $0.1 < $1.1 }
    }
}

// MARK: - 人员

struct PeopleTab: View {
    @ObservedObject var store: Store
    @State private var enrollMsg = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.owner?.samples.isEmpty ?? true {
                Text("第一步：先登记你自己。坐在平时的位置正对摄像头，点下面的按钮，会连拍几张。")
                    .foregroundStyle(.orange)
            }
            HStack {
                Button("登记我自己（正对摄像头）") {
                    AppController.shared.engine.enrollOwner { enrollMsg = $0 }
                }
                Button("新建人员") {
                    store.people.append(Person(name: "新人员", role: .trigger))
                }
                Text(enrollMsg).foregroundStyle(.secondary)
            }
            Text("登记别人最好的办法：在「触发记录」里点抓拍到的脸，选「标记为…」。也可以从照片添加，但工位上的真实抓拍识别更准。")
                .font(.caption).foregroundStyle(.secondary)
            List {
                ForEach($store.people) { $p in
                    PersonRow(store: store, person: $p)
                }
            }
        }
    }
}

struct PersonRow: View {
    @ObservedObject var store: Store
    @Binding var person: Person
    @State private var msg = ""

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                if person.isOwner {
                    Text("我（本人，永远不触发）").bold()
                } else {
                    TextField("名字", text: $person.name).frame(width: 140)
                    Picker("", selection: $person.role) {
                        Text("触发").tag(Role.trigger)
                        Text("不触发").tag(Role.ignore)
                    }.labelsHidden().frame(width: 100)
                }
                Text("\(person.samples.count) 个样本 \(msg)").font(.caption).foregroundStyle(.secondary)
            }
            ScrollView(.horizontal) {
                HStack {
                    ForEach(person.samples) { s in
                        FaceThumb(url: Paths.faces.appendingPathComponent(s.thumb), size: 48)
                            .contextMenu {
                                Button("删除这个样本") { store.deleteSample(person: person.id, sample: s.id) }
                            }
                    }
                }
            }
            VStack {
                Button("从照片添加…") {
                    let p = NSOpenPanel()
                    p.allowedContentTypes = [.image]
                    p.allowsMultipleSelection = true
                    if p.runModal() == .OK {
                        let res = p.urls.map { AppController.shared.engine.enrollFromFile($0, person: person.id) }
                        msg = res.joined(separator: "；")
                    }
                }
                Button("删除此人", role: .destructive) { store.deletePerson(person.id) }
            }
        }
        .padding(.vertical, 4)
    }
}

struct FaceThumb: View {
    let url: URL
    var size: CGFloat = 48
    var body: some View {
        Group {
            if let img = NSImage(contentsOf: url) {
                Image(nsImage: img).resizable().scaledToFill()
            } else {
                Color.gray.opacity(0.3)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - 办公室

struct OfficeTab: View {
    @ObservedObject var store: Store
    @State private var tick = 0

    private var office: OfficeMonitor { AppController.shared.engine.office }

    var body: some View {
        Form {
            Section {
                Toggle("只在办公室运行，离开自动停止", isOn: $store.config.officeEnabled)
                Picker("判断方式", selection: $store.config.officeMatch) {
                    Text("满足任一条件").tag(OfficeMatch.any)
                    Text("同时满足").tag(OfficeMatch.all)
                }.disabled(!store.config.officeEnabled)
                let (ok, why) = office.inOffice(store.config)
                Text(store.config.officeEnabled ? "现在：\(ok ? "在办公室" : "不在办公室")（\(why)）" : "未启用")
                    .foregroundStyle(.secondary).id(tick)
            }
            Section("定位范围") {
                Toggle("用定位判断", isOn: $store.config.geoEnabled)
                if let lat = store.config.geoLat, let lon = store.config.geoLon {
                    Text(String(format: "中心 %.5f, %.5f", lat, lon)).monospacedDigit()
                } else {
                    Text("还没设置位置").foregroundStyle(.secondary)
                }
                HStack {
                    Button("把当前位置设为办公室") {
                        if let l = office.location {
                            store.config.geoLat = l.coordinate.latitude
                            store.config.geoLon = l.coordinate.longitude
                        } else {
                            office.requestLocationNow()
                        }
                        tick += 1
                    }
                    if let l = office.location {
                        Text(String(format: "当前定位精度约 %.0f 米", l.horizontalAccuracy)).font(.caption)
                    } else {
                        Text("暂无定位（首次使用要在系统弹窗里允许定位，然后再点一次）").font(.caption)
                    }
                }
                NumRow(title: "半径", value: $store.config.geoRadius, range: 50...1000, step: 10, unit: " 米",
                       help: "Mac 靠周围 Wi-Fi 定位，误差几十米，建议 150 米以上。")
            }
            Section("办公室网络") {
                Toggle("用网络判断", isOn: $store.config.netEnabled)
                ForEach(store.config.networks) { n in
                    HStack {
                        Text(n.label)
                        Text("网关 \(n.gatewayIP) \(n.gatewayMAC)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("移除") { store.config.networks.removeAll { $0.id == n.id } }
                    }
                }
                HStack {
                    Button("添加当前网络") {
                        let n = OfficeNetwork(label: office.ssid ?? "网络 \(store.config.networks.count + 1)",
                                              gatewayIP: office.gatewayIP, gatewayMAC: office.gatewayMAC,
                                              ssid: office.ssid)
                        if !n.gatewayMAC.isEmpty || n.ssid != nil || !n.gatewayIP.isEmpty {
                            store.config.networks.append(n)
                        }
                    }
                    Text("当前：网关 \(office.gatewayIP) \(office.gatewayMAC) \(office.ssid ?? "")")
                        .font(.caption).foregroundStyle(.secondary).id(tick)
                    Button("刷新") { office.refreshNetwork(); DispatchQueue.main.asyncAfter(deadline: .now() + 1) { tick += 1 } }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 记录与统计

struct StatsTab: View {
    @ObservedObject var store: Store

    var body: some View {
        Form {
            Section("触发记录") {
                NumRow(title: "保留天数", value: $store.config.keepDays.asDouble, range: 1...90, unit: " 天")
                HStack {
                    Button("打开触发记录…") { AppController.shared.openRecords() }
                    Button("在 Finder 中显示") { NSWorkspace.shared.open(Paths.records) }
                }
            }
            Section("耗电统计（最近 7 天）") {
                Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 4) {
                    GridRow {
                        Text("日期"); Text("检测"); Text("触发"); Text("摄像头开启"); Text("平均耗时"); Text("CPU"); Text("进程能耗")
                    }.bold()
                    ForEach(days(), id: \.self) { d in
                        let s = store.stats[d] ?? DayStats()
                        GridRow {
                            Text(String(d.dropFirst(5)))
                            Text("\(s.checks)")
                            Text("\(s.triggers)")
                            Text(String(format: "%.0f 秒", s.cameraSec))
                            Text(String(format: "%.0f ms", s.checks > 0 ? s.analyzeMs / Double(s.checks) : 0))
                            Text(String(format: "%.1f 秒", s.cpuSec))
                            Text(String(format: "%.1f 焦", s.energyJ))
                        }.monospacedDigit()
                    }
                }
                Text("进程能耗来自系统的进程能耗计数（与活动监视器同源），不含摄像头硬件本身的功耗；摄像头的影响看「摄像头开启」时长。作参考：1 焦耳约等于 0.28 毫瓦时。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func days() -> [String] {
        (0..<7).map { Day.fmt.string(from: Date().addingTimeInterval(Double(-$0) * 86400)) }
    }
}
