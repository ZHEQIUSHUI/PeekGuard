import SwiftUI
import AppKit

// MARK: - 检测预览（调参用）

struct DebugView: View {
    @ObservedObject var store: Store
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("连续预览（按可疑时间隔）", isOn: $store.debugLive)
                    .onChange(of: store.debugLive) { _, _ in AppController.shared.engine.kick() }
                Button(checking ? "检测中…" : "检测一次") {
                    checking = true
                    AppController.shared.engine.manualCheck { checking = false }
                }.disabled(checking)
                Spacer()
                Text("状态：\(store.status) · \(stateText)").foregroundStyle(.secondary)
            }
            if let d = store.debug {
                Image(nsImage: annotate(d)).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Text(String(format: "%@ · %d 张脸 · 分析 %.0f ms", timeText(d.time), d.analysis.faces.count, d.analysis.ms))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(Array(d.analysis.faces.enumerated()), id: \.offset) { i, f in
                    Text("#\(i + 1) \(f.summary)").font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Color(nsColor: color(f.cls)))
                }
            } else {
                Spacer()
                Text("还没有检测结果。点「检测一次」看看摄像头里的判定情况。").foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(12)
        .onDisappear { store.debugLive = false }
    }

    private var stateText: String {
        switch store.guardState { case .idle: return "空闲"; case .suspect: return "可疑"; case .triggered: return "已触发" }
    }

    private func timeText(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f.string(from: d)
    }

    private func color(_ c: FaceClass) -> NSColor {
        switch c {
        case .main, .owner: return .systemGreen
        case .ignored: return .systemTeal
        case .threatKnown, .threatUnknown: return .systemRed
        case .unknownIgnored: return .systemOrange
        case .notLooking, .tooSmall: return .systemGray
        }
    }

    private func annotate(_ d: DebugSnapshot) -> NSImage {
        guard let cg = d.frame.cgImage else { return NSImage() }
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        // 镜像显示更符合照镜子的直觉
        return NSImage(size: NSSize(width: W, height: H), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()
            ctx.translateBy(x: W, y: H)
            ctx.scaleBy(x: -1, y: -1)
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
            ctx.restoreGState()
            for (i, f) in d.analysis.faces.enumerated() {
                let r = NSRect(x: (1 - f.box.maxX) * W, y: f.box.minY * H, width: f.box.width * W, height: f.box.height * H)
                let c = color(f.cls)
                c.setStroke()
                let p = NSBezierPath(rect: r)
                p.lineWidth = max(3, W / 300)
                p.stroke()
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.boldSystemFont(ofSize: max(16, W / 50)),
                    .foregroundColor: NSColor.white,
                    .backgroundColor: c.withAlphaComponent(0.8),
                ]
                ("#\(i + 1) " + f.cls.label + (f.name.isEmpty ? "" : " " + f.name) as NSString)
                    .draw(at: NSPoint(x: r.minX, y: max(0, r.minY - max(22, W / 40))), withAttributes: attrs)
            }
            // 本人范围参考线：中间区域
            let off = AppController.shared.store.config.selfMaxCenterOffset
            NSColor.systemGreen.withAlphaComponent(0.35).setStroke()
            let guide = NSBezierPath()
            guide.lineWidth = 2
            guide.setLineDash([8, 8], count: 2, phase: 0)
            for x in [0.5 - off, 0.5 + off] {
                guide.move(to: NSPoint(x: x * W, y: 0)); guide.line(to: NSPoint(x: x * W, y: H))
            }
            guide.stroke()
            return true
        }
    }
}

// MARK: - 触发记录

struct RecordsView: View {
    @ObservedObject var store: Store
    @State private var selection: UUID?
    @State private var filter = "all"

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                Picker("", selection: $filter) {
                    Text("全部").tag("all")
                    Text("触发").tag("trigger")
                    Text("陌生人观察").tag("observe")
                }.pickerStyle(.segmented).padding(8)
                List(filtered, selection: $selection) { r in
                    HStack {
                        FaceThumb(url: r.dir.appendingPathComponent(r.faces.first?.crop ?? r.image), size: 40)
                        VStack(alignment: .leading) {
                            Text(timeText(r.time)).font(.callout)
                            Text(summary(r)).font(.caption).foregroundStyle(r.kind == "trigger" ? .red : .secondary)
                        }
                    }.tag(r.id)
                }
            }
            .frame(minWidth: 260)
        } detail: {
            if let id = selection, let r = store.records.first(where: { $0.id == id }) {
                RecordDetail(store: store, record: r)
            } else {
                Text("选择一条记录").foregroundStyle(.secondary)
            }
        }
    }

    private var filtered: [Record] { filter == "all" ? store.records : store.records.filter { $0.kind == filter } }

    private func summary(_ r: Record) -> String {
        let who = r.faces.filter { $0.cls != FaceClass.notLooking.label }
            .map { $0.name.isEmpty ? "陌生人" : $0.name }
        let names = Array(Set(who)).sorted().joined(separator: "、")
        return (r.kind == "trigger" ? "触发" : "观察") + (names.isEmpty ? "" : "：" + names)
    }

    private func timeText(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "M月d日 HH:mm:ss"; return f.string(from: d)
    }
}

struct RecordDetail: View {
    @ObservedObject var store: Store
    let record: Record
    @State private var askName = false
    @State private var newName = ""
    @State private var pendingFace: FaceRecord?
    @State private var msg = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let img = NSImage(contentsOf: record.dir.appendingPathComponent(record.image)) {
                    Image(nsImage: img).resizable().scaledToFit().frame(maxHeight: 360)
                }
                if !record.actions.isEmpty {
                    Text("执行了：" + record.actions.joined(separator: "，")).foregroundStyle(.secondary)
                }
                ForEach(record.faces) { f in
                    HStack(spacing: 12) {
                        FaceThumb(url: record.dir.appendingPathComponent(f.crop), size: 80)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(f.name.isEmpty ? "未识别" : f.name).bold()
                            Text(f.cls + (f.emb != nil ? String(format: " · 相似度 %.2f", f.sim) : ""))
                                .font(.caption)
                            Text(String(format: "偏转 %.0f° 俯仰 %.0f°", f.yaw ?? 0, f.pitch ?? 0))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if f.emb != nil {
                            Menu("标记为…") {
                                ForEach(store.people) { p in
                                    Button(p.isOwner ? "我" : p.name) { assign(f, to: p.id) }
                                }
                                Divider()
                                Button("新人员…") { pendingFace = f; newName = ""; askName = true }
                            }.frame(width: 110)
                        } else {
                            Text("没正对屏幕，不能登记").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if !msg.isEmpty { Text(msg).foregroundStyle(.green) }
                HStack {
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([record.dir]) }
                    Button("删除这条记录", role: .destructive) { store.deleteRecord(record) }
                }
            }
            .padding()
        }
        .alert("新人员", isPresented: $askName) {
            TextField("名字", text: $newName)
            Button("添加") {
                guard let f = pendingFace else { return }
                let p = Person(name: newName.isEmpty ? "新人员" : newName, role: .trigger)
                store.people.append(p)
                assign(f, to: p.id)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("新人员默认设为「触发」，可在设置 → 人员里修改。")
        }
    }

    private func assign(_ f: FaceRecord, to pid: UUID) {
        guard let e = f.emb else { return }
        let png = try? Data(contentsOf: record.dir.appendingPathComponent(f.crop))
        store.addSample(to: pid, emb: e, thumbPNG: png)
        var r = record
        if let i = r.faces.firstIndex(where: { $0.id == f.id }) {
            r.faces[i].personID = pid
            r.faces[i].name = store.people.first { $0.id == pid }?.name ?? ""
        }
        store.saveRecordMeta(r)
        msg = "已添加为 \(store.people.first { $0.id == pid }?.name ?? "") 的样本"
    }
}
