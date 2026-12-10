import AppKit

// 命令行自检：PeekGuard --analyze 输出目录 图片...
// 对每张图做检测 + 对齐 + 特征，打印结果和两两相似度，对齐后的人脸存到输出目录
let args = CommandLine.arguments
if args.count >= 3, args[1] == "--analyze" {
    let outDir = URL(fileURLWithPath: args[2])
    try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let an = FaceAnalyzer()
    if let e = an.modelError { print("模型错误:", e); exit(1) }
    var cfg = Config()
    cfg.selfMinHeight = 2           // 自检时不认"本人"，所有正脸都做识别
    cfg.maxYawDeg = 90; cfg.maxPitchDeg = 90; cfg.minOtherHeight = 0
    var all: [(String, [Float])] = []
    for path in args.dropFirst(3) {
        guard let cg = Img.load(URL(fileURLWithPath: path)), let fr = Frame(cgImage: cg) else { print("读不了", path); continue }
        let a = an.analyze(fr, cfg: cfg, people: [])
        let base = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        print(String(format: "%@ %dx%d %d 张脸 %.1f ms", base, fr.width, fr.height, a.faces.count, a.ms))
        for (i, f) in a.faces.enumerated() {
            let tag = "\(base)#\(i)"
            print("  ", tag, String(format: "box=(%.3f,%.3f,%.3f,%.3f)", f.box.minX, f.box.minY, f.box.width, f.box.height), f.summary)
            if let e = f.embedding {
                all.append((tag, e))
                print("     emb[0..4]", e.prefix(5).map { String(format: "%.4f", $0) }.joined(separator: " "))
                if let img = f.aligned, let d = Img.png(img) { try? d.write(to: outDir.appendingPathComponent(tag + ".png")) }
                let raw = e.map { String($0) }.joined(separator: ",")
                try? raw.write(to: outDir.appendingPathComponent(tag + ".emb.txt"), atomically: true, encoding: .utf8)
            }
        }
    }
    // 计时：重复跑第一张图 20 次
    if let p = args.dropFirst(3).first, let cg = Img.load(URL(fileURLWithPath: p)), let fr = Frame(cgImage: cg) {
        var ms: [Double] = []
        for _ in 0..<20 { ms.append(an.analyze(fr, cfg: cfg, people: []).ms) }
        print(String(format: "计时 %@：中位 %.1f ms", p, ms.sorted()[ms.count / 2]))
    }
    print("两两相似度:")
    for i in 0..<all.count {
        for j in (i + 1)..<all.count where i + 1 < all.count {
            print(String(format: "  %@ ~ %@ = %.3f", all[i].0, all[j].0, FaceAnalyzer.cosine(all[i].1, all[j].1)))
        }
    }
    exit(0)
}

// 功耗压测：PeekGuard --bench 秒数 间隔秒 图片（间隔 0 = 连续跑）
if args.count >= 5, args[1] == "--bench", let dur = Double(args[2]), let gap = Double(args[3]) {
    let an = FaceAnalyzer()
    guard let cg = Img.load(URL(fileURLWithPath: args[4])), let fr = Frame(cgImage: cg) else { print("读不了图"); exit(1) }
    let cfg = Config()
    let t0 = Date()
    var n = 0, faces = 0
    while Date().timeIntervalSince(t0) < dur {
        // 每次新建 Frame，模拟真实取帧后的完整流程（含转 CGImage）
        let f = Frame(cgImage: cg) ?? fr
        faces = an.analyze(f, cfg: cfg, people: []).faces.count
        n += 1
        if gap > 0 { Thread.sleep(forTimeInterval: gap) }
    }
    print(String(format: "bench: %d 次, %d 张脸/次, %.1f 秒, CPU %.2f 秒", n, faces, Date().timeIntervalSince(t0), Engine.cpuSeconds()))
    exit(0)
}

let app = NSApplication.shared
let delegate = AppController()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
