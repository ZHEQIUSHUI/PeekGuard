import Foundation
import AVFoundation
import AppKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - 一帧图像（BGRA，首行在上）

final class Frame {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let data: Data
    let time = Date()

    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    init(pixelBuffer pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        width = CVPixelBufferGetWidth(pb)
        height = CVPixelBufferGetHeight(pb)
        bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        if let base = CVPixelBufferGetBaseAddress(pb) {
            data = Data(bytes: base, count: bytesPerRow * height)
        } else {
            data = Data(count: bytesPerRow * height)
        }
    }

    init?(cgImage img: CGImage) {
        let w = img.width, h = img.height, bpr = img.width * 4
        var buf = Data(count: bpr * h)
        let ok = buf.withUnsafeMutableBytes { p -> Bool in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: bpr, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: Frame.bitmapInfo) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        width = w; height = h; bytesPerRow = bpr; data = buf
    }

    lazy var cgImage: CGImage? = {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: Frame.bitmapInfo), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }()
}

// MARK: - 图像工具

enum Img {
    static func load(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 2000]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    static func scaled(_ img: CGImage, maxSide: Int) -> CGImage {
        let s = Double(maxSide) / Double(max(img.width, img.height))
        if s >= 1 { return img }
        let w = Int(Double(img.width) * s), h = Int(Double(img.height) * s)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: Frame.bitmapInfo) else { return img }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? img
    }

    /// rect 为归一化坐标（左上为原点），按比例外扩后裁剪
    static func crop(_ img: CGImage, normRect r: CGRect, expand: Double = 1.4, maxSide: Int = 160) -> CGImage? {
        let W = Double(img.width), H = Double(img.height)
        let cx = r.midX * W, cy = r.midY * H
        let side = max(r.width * W, r.height * H) * expand
        let rect = CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: W, height: H)).integral
        guard let c = img.cropping(to: rect) else { return nil }
        return scaled(c, maxSide: maxSide)
    }

    static func encode(_ img: CGImage, type: UTType, quality: Double = 0.75) -> Data? {
        let d = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(d, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? d as Data : nil
    }
    static func jpeg(_ img: CGImage, quality: Double = 0.75) -> Data? { encode(img, type: .jpeg, quality: quality) }
    static func png(_ img: CGImage) -> Data? { encode(img, type: .png) }
}

// MARK: - 摄像头：按需取一帧，取完即关（快速模式下短暂保持）

final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "peekguard.camera")
    private var configuredHD: Bool?
    private var device: AVCaptureDevice?
    private var pending: ((Frame?) -> Void)?
    private var keepAlive = false
    private var warmUntil = Date.distantPast
    private var framesSeen = 0
    private var stopItem: DispatchWorkItem?
    private var deadlineItem: DispatchWorkItem?
    private var runningSince: Date?

    /// 累计开启秒数（主线程读取后清零）
    private var onSeconds = 0.0
    private let lock = NSLock()

    static let warmup = 0.45      // 刚打开时曝光还没稳定，丢掉前几帧
    static let linger = 2.5       // 快速模式下取完帧后保持开启的时间

    static func pickDevice() -> AVCaptureDevice? {
        let ds = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera],
                                                  mediaType: .video, position: .unspecified)
        return ds.devices.first ?? AVCaptureDevice.default(for: .video)
    }

    static var authorized: Bool { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }

    /// 其他应用（视频会议等）正在用摄像头
    var busyElsewhere: Bool {
        (device ?? Camera.pickDevice())?.isInUseByAnotherApplication ?? false
    }

    func takeOnSeconds() -> Double {
        lock.lock(); defer { lock.unlock() }
        var s = onSeconds
        onSeconds = 0
        if let r = runningSince {
            s += Date().timeIntervalSince(r)
            runningSince = Date()
        }
        return s
    }

    private func configure(hd: Bool) -> Bool {
        if configuredHD == hd { return true }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if configuredHD == nil {
            guard let dev = Camera.pickDevice(), let input = try? AVCaptureDeviceInput(device: dev),
                  session.canAddInput(input) else { return false }
            device = dev
            session.addInput(input)
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else { return false }
            session.addOutput(output)
        }
        let preset: AVCaptureSession.Preset = hd ? .hd1280x720 : .vga640x480
        session.sessionPreset = session.canSetSessionPreset(preset) ? preset : .high
        configuredHD = hd
        return true
    }

    func grab(hd: Bool, keepAlive: Bool, completion: @escaping (Frame?) -> Void) {
        queue.async {
            self.stopItem?.cancel()
            guard self.configure(hd: hd) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            self.pending = completion
            self.keepAlive = keepAlive
            self.framesSeen = 0
            if !self.session.isRunning {
                self.session.startRunning()
                self.lock.lock(); self.runningSince = Date(); self.lock.unlock()
                self.warmUntil = Date().addingTimeInterval(Camera.warmup)
            } else {
                self.warmUntil = Date.distantPast
            }
            let dl = DispatchWorkItem { [weak self] in self?.deliver(nil) }
            self.deadlineItem = dl
            self.queue.asyncAfter(deadline: .now() + 4, execute: dl)
        }
    }

    func stop() {
        queue.async { self.stopNow() }
    }

    private func stopNow() {
        stopItem?.cancel()
        if session.isRunning { session.stopRunning() }
        lock.lock()
        if let r = runningSince { onSeconds += Date().timeIntervalSince(r) }
        runningSince = nil
        lock.unlock()
    }

    private func deliver(_ f: Frame?) {
        deadlineItem?.cancel()
        guard let c = pending else { return }
        pending = nil
        if keepAlive {
            let item = DispatchWorkItem { [weak self] in self?.stopNow() }
            stopItem = item
            queue.asyncAfter(deadline: .now() + Camera.linger, execute: item)
        } else {
            stopNow()
        }
        DispatchQueue.main.async { c(f) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard pending != nil else { return }
        framesSeen += 1
        guard Date() >= warmUntil, framesSeen >= 2,
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        deliver(Frame(pixelBuffer: pb))
    }
}
