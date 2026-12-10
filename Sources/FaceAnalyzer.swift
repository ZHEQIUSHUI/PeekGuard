import Foundation
import Vision
import CoreML
import AppKit

enum FaceClass: String {
    case main           // 画面中间的大脸，视为本人
    case owner          // 识别为本人
    case ignored        // 名单里"不触发"的人
    case notLooking     // 没朝向屏幕
    case tooSmall       // 太远
    case threatKnown    // 名单里"触发"的人
    case threatUnknown  // 陌生人，且陌生人策略=触发
    case unknownIgnored // 陌生人，且陌生人策略=不触发

    var label: String {
        switch self {
        case .main: return "本人(中间)"
        case .owner: return "本人(识别)"
        case .ignored: return "不触发"
        case .notLooking: return "没看屏幕"
        case .tooSmall: return "太远"
        case .threatKnown: return "触发"
        case .threatUnknown: return "陌生人·触发"
        case .unknownIgnored: return "陌生人·不触发"
        }
    }
    var isThreat: Bool { self == .threatKnown || self == .threatUnknown }
}

struct FaceInfo {
    var box: CGRect                 // 归一化，左上为原点
    var yaw: Double?                // 度
    var pitch: Double?
    var cls: FaceClass = .notLooking
    var embedding: [Float]?
    var personID: UUID?
    var name = ""
    var sim: Float = 0
    var aligned: CGImage?
    let obs: VNFaceObservation

    var summary: String {
        var s = cls.label
        if !name.isEmpty { s += " " + name }
        if embedding != nil { s += String(format: " 相似度%.2f", sim) }
        if let yaw { s += String(format: " 偏转%.0f°", yaw) }
        if let pitch { s += String(format: " 俯仰%.0f°", pitch) }
        s += String(format: " 高%.0f%%", box.height * 100)
        return s
    }
}

struct Analysis {
    var faces: [FaceInfo]
    var ms: Double
    var threat: Bool { faces.contains { $0.cls.isThreat } }
}

struct DebugSnapshot {
    let frame: Frame
    let analysis: Analysis
    let time = Date()
}

final class FaceAnalyzer {
    private var model: MLModel?
    private(set) var modelError: String?

    init() {
        guard let url = Bundle.main.url(forResource: "FaceNet", withExtension: "mlmodelc") else {
            modelError = "应用包里缺少 FaceNet.mlmodelc"
            return
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndNeuralEngine
        do { model = try MLModel(contentsOf: url, configuration: cfg) }
        catch { modelError = "人脸识别模型加载失败：\(error.localizedDescription)" }
    }

    // MARK: 检测

    func detect(_ frame: Frame) -> [FaceInfo] {
        guard let cg = frame.cgImage else { return [] }
        let req = VNDetectFaceRectanglesRequest()
        req.revision = VNDetectFaceRectanglesRequestRevision3
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        return (req.results ?? []).map { o in
            let b = o.boundingBox
            return FaceInfo(box: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height),
                            yaw: o.yaw.map { $0.doubleValue * 180 / .pi },
                            pitch: o.pitch.map { $0.doubleValue * 180 / .pi },
                            obs: o)
        }
    }

    // MARK: 特征

    func embed(_ frame: Frame, faces: inout [FaceInfo], indices: [Int]) {
        guard !indices.isEmpty, model != nil, let cg = frame.cgImage else { return }
        let req = VNDetectFaceLandmarksRequest()
        req.inputFaceObservations = indices.map { faces[$0].obs }
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        let size = CGSize(width: frame.width, height: frame.height)
        for r in req.results ?? [] {
            // 结果顺序不保证，按框中心就近对应
            let c = CGPoint(x: r.boundingBox.midX, y: r.boundingBox.midY)
            guard let idx = indices.min(by: {
                dist(faces[$0].obs.boundingBox, c) < dist(faces[$1].obs.boundingBox, c)
            }), let lm = r.landmarks, let pts = fivePoints(lm, size: size),
                  let (arr, img) = aligned(frame, pts), let e = run(arr) else { continue }
            faces[idx].embedding = e
            faces[idx].aligned = img
        }
    }

    private func dist(_ b: CGRect, _ c: CGPoint) -> CGFloat { hypot(b.midX - c.x, b.midY - c.y) }

    /// 左眼、右眼、鼻尖、左嘴角、右嘴角（图像坐标，左上原点；"左"指图像左侧）
    private func fivePoints(_ lm: VNFaceLandmarks2D, size: CGSize) -> [CGPoint]? {
        func pts(_ r: VNFaceLandmarkRegion2D?) -> [CGPoint]? {
            guard let r, r.pointCount > 0 else { return nil }
            return r.pointsInImage(imageSize: size).map { CGPoint(x: $0.x, y: size.height - $0.y) }
        }
        func mean(_ p: [CGPoint]) -> CGPoint {
            CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
        }
        guard let le = pts(lm.leftEye), let re = pts(lm.rightEye), let lips = pts(lm.outerLips),
              let m1 = lips.min(by: { $0.x < $1.x }), let m2 = lips.max(by: { $0.x < $1.x }) else { return nil }
        var e1 = pts(lm.leftPupil).map(mean) ?? mean(le)
        var e2 = pts(lm.rightPupil).map(mean) ?? mean(re)
        if e1.x > e2.x { swap(&e1, &e2) }
        let nose = pts(lm.noseCrest)?.max(by: { $0.y < $1.y })
            ?? pts(lm.nose).map(mean)
            ?? CGPoint(x: (e1.x + e2.x) / 2, y: (e1.y + m1.y) / 2)
        return [e1, e2, nose, m1, m2]
    }

    /// ArcFace 112×112 标准五点
    private static let template: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014), CGPoint(x: 56.0252, y: 71.7366),
        CGPoint(x: 41.5493, y: 92.3655), CGPoint(x: 70.7299, y: 92.2041),
    ]

    /// 相似变换对齐到 112×112，输出模型输入 [1,3,112,112]（RGB，(x-127.5)/127.5）和预览图
    private func aligned(_ f: Frame, _ src: [CGPoint]) -> (MLMultiArray, CGImage)? {
        let dst = FaceAnalyzer.template
        let n = Double(src.count)
        let msx = src.map { Double($0.x) }.reduce(0, +) / n, msy = src.map { Double($0.y) }.reduce(0, +) / n
        let mdx = dst.map { Double($0.x) }.reduce(0, +) / n, mdy = dst.map { Double($0.y) }.reduce(0, +) / n
        var n1 = 0.0, n2 = 0.0, den = 0.0
        for i in 0..<src.count {
            let px = Double(src[i].x) - msx, py = Double(src[i].y) - msy
            let qx = Double(dst[i].x) - mdx, qy = Double(dst[i].y) - mdy
            n1 += px * qx + py * qy
            n2 += px * qy - py * qx
            den += px * px + py * py
        }
        guard den > 1e-6 else { return nil }
        let a = n1 / den, b = n2 / den
        let tx = mdx - (a * msx - b * msy), ty = mdy - (b * msx + a * msy)
        let s2 = a * a + b * b
        guard s2 > 1e-12 else { return nil }

        let S = 112
        guard let arr = try? MLMultiArray(shape: [1, 3, NSNumber(value: S), NSNumber(value: S)], dataType: .float32) else { return nil }
        let out = arr.dataPointer.bindMemory(to: Float.self, capacity: 3 * S * S)
        var preview = [UInt8](repeating: 255, count: S * S * 4)
        let W = f.width, H = f.height, bpr = f.bytesPerRow
        f.data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for v in 0..<S {
                for u in 0..<S {
                    let qx = Double(u) - tx, qy = Double(v) - ty
                    let sx = (a * qx + b * qy) / s2, sy = (-b * qx + a * qy) / s2
                    var rgb = (0.0, 0.0, 0.0)
                    let x0 = Int(floor(sx)), y0 = Int(floor(sy))
                    if x0 >= 0, y0 >= 0, x0 + 1 < W, y0 + 1 < H {
                        let fx = sx - Double(x0), fy = sy - Double(y0)
                        func px(_ x: Int, _ y: Int, _ c: Int) -> Double { Double(p[y * bpr + x * 4 + c]) }
                        func bil(_ c: Int) -> Double {
                            let t = px(x0, y0, c) * (1 - fx) + px(x0 + 1, y0, c) * fx
                            let d = px(x0, y0 + 1, c) * (1 - fx) + px(x0 + 1, y0 + 1, c) * fx
                            return t * (1 - fy) + d * fy
                        }
                        rgb = (bil(2), bil(1), bil(0))   // BGRA → RGB
                    }
                    let o = v * S + u
                    out[o] = Float((rgb.0 - 127.5) / 127.5)
                    out[S * S + o] = Float((rgb.1 - 127.5) / 127.5)
                    out[2 * S * S + o] = Float((rgb.2 - 127.5) / 127.5)
                    preview[o * 4] = UInt8(rgb.0.rounded())
                    preview[o * 4 + 1] = UInt8(rgb.1.rounded())
                    preview[o * 4 + 2] = UInt8(rgb.2.rounded())
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(preview) as CFData),
              let img = CGImage(width: S, height: S, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: S * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return (arr, img)
    }

    private func run(_ arr: MLMultiArray) -> [Float]? {
        guard let model,
              let input = try? MLDictionaryFeatureProvider(dictionary: ["img": MLFeatureValue(multiArray: arr)]),
              let out = try? model.prediction(from: input),
              let e = out.featureValue(for: "emb")?.multiArrayValue else { return nil }
        var v = (0..<e.count).map { Float(truncating: e[$0]) }
        let norm = sqrt(v.reduce(0) { $0 + $1 * $1 })
        guard norm > 0 else { return nil }
        for i in v.indices { v[i] /= norm }
        return v
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        var s: Float = 0
        for i in a.indices { s += a[i] * b[i] }
        return s
    }

    // MARK: 判定

    func analyze(_ frame: Frame, cfg: Config, people: [Person]) -> Analysis {
        let t0 = CFAbsoluteTimeGetCurrent()
        var faces = detect(frame)

        let cands = faces.indices.filter {
            let f = faces[$0]
            return f.box.height >= cfg.selfMinHeight && f.box.height <= cfg.selfMaxHeight
                && abs(f.box.midX - 0.5) <= cfg.selfMaxCenterOffset
        }
        let mainIdx = cands.max { faces[$0].box.height < faces[$1].box.height }
        if let m = mainIdx { faces[m].cls = .main }

        var toEmbed: [Int] = []
        for i in faces.indices where i != mainIdx {
            let f = faces[i]
            if f.box.height < cfg.minOtherHeight { faces[i].cls = .tooSmall; continue }
            let looking = abs(f.yaw ?? 0) <= cfg.maxYawDeg && abs(f.pitch ?? 0) <= cfg.maxPitchDeg
            if !looking { faces[i].cls = .notLooking; continue }
            toEmbed.append(i)
        }
        embed(frame, faces: &faces, indices: toEmbed)

        let unknownCls: FaceClass = cfg.unknownPolicy == .trigger ? .threatUnknown : .unknownIgnored
        for i in toEmbed {
            guard let e = faces[i].embedding else { faces[i].cls = unknownCls; continue }
            var best: (Person, Float)?
            for p in people {
                for s in p.samples {
                    let c = FaceAnalyzer.cosine(e, s.emb)
                    if best == nil || c > best!.1 { best = (p, c) }
                }
            }
            faces[i].sim = best?.1 ?? 0
            if let (p, s) = best, s >= Float(cfg.matchThreshold) {
                faces[i].personID = p.id
                faces[i].name = p.name
                faces[i].cls = p.isOwner ? .owner : (p.role == .trigger ? .threatKnown : .ignored)
            } else {
                faces[i].cls = unknownCls
            }
        }
        return Analysis(faces: faces, ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }

    /// 取画面里最大的人脸算特征（登记用）
    func embedLargest(_ frame: Frame, maxYaw: Double = 25) -> FaceInfo? {
        var faces = detect(frame)
        guard let i = faces.indices.max(by: { faces[$0].box.height < faces[$1].box.height }) else { return nil }
        if let y = faces[i].yaw, abs(y) > maxYaw { return nil }
        embed(frame, faces: &faces, indices: [i])
        return faces[i].embedding == nil ? nil : faces[i]
    }
}
