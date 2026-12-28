import AVFoundation
import Combine
import CoreGraphics
import Foundation
import Photos
import UIKit
import Vision

/// 一次构图分析的结果。坐标都是 0...1 的归一化坐标，原点在左上角，
/// 直接乘以取景框的宽高就能画到屏幕上。
struct CompositionResult: Equatable {
    var subjectBox: CGRect
    var targetBox: CGRect
    var guidance: String
    var score: Int
    var aligned: Bool
    var subjectKind: String
    var horizonDegrees: Double
}

final class CameraManager: NSObject, ObservableObject {
    @Published var isAuthorized = false
    @Published var isRunning = false
    @Published var isScanning = false
    @Published var isFrontCamera = false
    @Published var showGrid = true
    @Published var zoomFactor: CGFloat = 1.0
    @Published var composition: CompositionResult?
    @Published var statusText = "正在准备相机…"
    @Published var savedFlash = false
    /// 模拟器演示模式：模拟器没有真摄像头，用合成画面模拟取景，
    /// 构图框、引导文案、评分走和真机相同的界面逻辑。
    @Published var isDemoMode = false
    @Published var demoSubjectBox = CGRect(x: 0.33, y: 0.25, width: 0.34, height: 0.5)

    let session = AVCaptureSession()
    weak var previewLayer: AVCaptureVideoPreviewLayer?

    private let sessionQueue = DispatchQueue(label: "camera.session")
    private let analysisQueue = DispatchQueue(label: "camera.analysis")
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var deviceInput: AVCaptureDeviceInput?
    private var currentDevice: AVCaptureDevice?
    private var isConfigured = false
    private var isAnalyzing = false
    private var lastAnalysisTime = Date.distantPast
    private var scanningFlag = false
    private var demoTimer: Timer?
    private var demoTime: Double = 0

    // MARK: - 生命周期

    func start() {
        #if targetEnvironment(simulator)
        // 模拟器默认没有摄像头，进演示模式；但如果装了 SimulatorCamera 这类
        // 假摄像头工具、能拿到设备，就走真机相同的取景和 Vision 识别路径。
        if AVCaptureDevice.default(for: .video) == nil {
            isDemoMode = true
            isAuthorized = true
            isRunning = true
            statusText = "模拟演示模式，点「AI 构图」看引导"
            startDemoFeed()
            return
        }
        #endif
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            isAuthorized = true
            configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.isAuthorized = granted
                    if granted {
                        self?.configureAndRun()
                    } else {
                        self?.statusText = "没有相机权限，去设置里打开"
                    }
                }
            }
        default:
            isAuthorized = false
            statusText = "没有相机权限，去设置里打开"
        }
    }

    func stop() {
        demoTimer?.invalidate()
        demoTimer = nil
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
            DispatchQueue.main.async { self.isRunning = false }
        }
    }

    private func configureAndRun() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.isConfigured {
                self.configureSession(position: .back)
            }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            DispatchQueue.main.async {
                self.isRunning = self.session.isRunning
                if self.isRunning && self.composition == nil && !self.isScanning {
                    self.statusText = "点「AI 构图」开始引导"
                }
            }
        }
    }

    private func configureSession(position: AVCaptureDevice.Position) {
        session.beginConfiguration()
        if session.canSetSessionPreset(.photo) {
            session.sessionPreset = .photo
        }

        // 输入
        if let old = deviceInput {
            session.removeInput(old)
            deviceInput = nil
        }
        guard let device = Self.bestDevice(position: position),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            DispatchQueue.main.async { self.statusText = "找不到可用摄像头" }
            return
        }
        session.addInput(input)
        deviceInput = input
        currentDevice = device

        // 拍照输出：质量优先，让系统计算摄影管线（多帧合成等）参与加工
        if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
        }
        photoOutput.maxPhotoQualityPrioritization = .quality
        // 不开 deferred photo delivery：当前拍照回调只处理 didFinishProcessingPhoto，
        // 没有处理 deferred proxy，开了可能有照片走 proxy 回调而没被保存。
        // （原代码写的 isAutoDeferredPhotoProcessingEnabled 不是 SDK 里的属性名，
        // 正确名是 isAutoDeferredPhotoDeliveryEnabled，CI 编译因此报错。）

        // 视频帧输出：给 Vision 实时分析用
        if !session.outputs.contains(videoOutput), session.canAddOutput(videoOutput) {
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: analysisQueue)
            session.addOutput(videoOutput)
        }

        applyOrientation(position: position)
        session.commitConfiguration()
        isConfigured = true
    }

    private func applyOrientation(position: AVCaptureDevice.Position) {
        for output in [photoOutput, videoOutput] as [AVCaptureOutput] {
            guard let connection = output.connection(with: .video) else { continue }
            if #available(iOS 17.0, *), connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            } else if connection.isVideoOrientationSupported {
                connection.videoOrientation = .portrait
            }
            if output === videoOutput, connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = (position == .front)
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let connection = self.previewLayer?.connection else { return }
            if #available(iOS 17.0, *), connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            } else if connection.isVideoOrientationSupported {
                connection.videoOrientation = .portrait
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = (position == .front)
            }
        }
    }

    /// 预览层创建或切换摄像头后调用，保证预览方向和镜像与当前摄像头一致。
    func applyPreviewOrientation() {
        guard let connection = previewLayer?.connection else { return }
        if #available(iOS 17.0, *), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        } else if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = isFrontCamera
        }
    }

    private static func bestDevice(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = position == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInWideAngleCamera]
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: types, mediaType: .video, position: position
        )
        // 模拟器假摄像头可能不在上面的设备类型里，兜底拿默认视频设备。
        return discovery.devices.first ?? AVCaptureDevice.default(for: .video)
    }

    // MARK: - 操作

    // MARK: - 模拟演示模式

    private func startDemoFeed() {
        demoTimer?.invalidate()
        demoTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.demoTick()
        }
    }

    /// 假主体在画面里缓慢游走，构图结果按真机相同的三分法规则算，
    /// 这样在模拟器里就能看框、箭头、文案和评分对不对。
    private func demoTick() {
        demoTime += 0.1
        let centerX = 0.5 + 0.24 * sin(demoTime * 0.45)
        let centerY = 0.46 + 0.14 * cos(demoTime * 0.32)
        let box = CGRect(x: centerX - 0.17, y: centerY - 0.25, width: 0.34, height: 0.5)
        demoSubjectBox = box
        guard isScanning else { return }

        let thirds: [CGFloat] = [1.0 / 3.0, 2.0 / 3.0]
        let targetCenter = CGPoint(
            x: thirds.min(by: { abs($0 - centerX) < abs($1 - centerX) }) ?? 0.5,
            y: thirds.min(by: { abs($0 - centerY) < abs($1 - centerY) }) ?? 0.5
        )
        let targetBox = CGRect(
            x: min(max(targetCenter.x - box.width / 2, 0), 1 - box.width),
            y: min(max(targetCenter.y - box.height / 2, 0), 1 - box.height),
            width: box.width,
            height: box.height
        )
        let dx = targetCenter.x - centerX
        let dy = targetCenter.y - centerY
        let aligned = abs(dx) < 0.04 && abs(dy) < 0.04
        let guidance: String
        if aligned {
            guidance = "对齐了，可以拍（模拟）"
        } else if abs(dx) >= abs(dy) {
            guidance = dx > 0 ? "手机向左转一点" : "手机向右转一点"
        } else {
            guidance = dy > 0 ? "手机向上抬一点" : "手机向下压一点"
        }
        let distance = Double(sqrt(dx * dx + dy * dy))
        let score = max(0, min(100, Int(100 - distance * 160)))
        composition = CompositionResult(
            subjectBox: box,
            targetBox: targetBox,
            guidance: guidance,
            score: score,
            aligned: aligned,
            subjectKind: "模拟主体",
            horizonDegrees: 0
        )
        statusText = guidance
    }

    func switchCamera() {
        if isDemoMode {
            statusText = "模拟模式没有前后摄像头，真机上再试切换"
            return
        }
        let nextFront = !isFrontCamera
        isFrontCamera = nextFront
        composition = nil
        zoomFactor = 1.0
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureSession(position: nextFront ? .front : .back)
            if !self.session.isRunning { self.session.startRunning() }
        }
    }

    func setZoom(_ factor: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            let maxZoom = min(device.activeFormat.videoMaxZoomFactor, 8.0)
            let clamped = max(1.0, min(factor, maxZoom))
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                DispatchQueue.main.async { self.zoomFactor = clamped }
            } catch {
                DispatchQueue.main.async { self.statusText = "变焦失败：\(error.localizedDescription)" }
            }
        }
    }

    /// 点击取景框对焦。point 是取景框内的坐标。
    func focus(at point: CGPoint) {
        guard let layer = previewLayer else { return }
        let devicePoint = layer.captureDevicePointConverted(fromLayerPoint: point)
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch { }
        }
    }

    func toggleScanning() {
        isScanning.toggle()
        scanningFlag = isScanning
        if isScanning {
            statusText = "正在看画面…"
        } else {
            composition = nil
            statusText = "点「AI 构图」开始引导"
        }
    }

    func capturePhoto() {
        if isDemoMode {
            statusText = "模拟模式不能真拍照，装到 iPhone 上拍"
            savedFlash = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.savedFlash = false
            }
            return
        }
        let settings: AVCapturePhotoSettings
        if photoOutput.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            settings = AVCapturePhotoSettings()
        }
        settings.photoQualityPrioritization = .quality
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        if let device = currentDevice, device.hasFlash {
            settings.flashMode = .auto
        }
        statusText = "拍照中…"
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    private func savePhoto(data: Data) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { self?.statusText = "没有相册权限，照片没存上" }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
            } completionHandler: { success, error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if success {
                        self.statusText = "已保存到相册"
                        self.savedFlash = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            self.savedFlash = false
                        }
                    } else {
                        self.statusText = "保存失败：\(error?.localizedDescription ?? "未知错误")"
                    }
                }
            }
        }
    }

    // MARK: - 构图分析

    private func analyze(pixelBuffer: CVPixelBuffer) {
        let faceRequest = VNDetectFaceRectanglesRequest()
        let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
        let horizonRequest = VNDetectHorizonRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([faceRequest, saliencyRequest, horizonRequest])
        } catch {
            return
        }

        var subjectBox: CGRect?
        var subjectKind = "主体"

        // 有人脸时以人脸为锚，往下扩出上半身范围
        if let faces = faceRequest.results, !faces.isEmpty {
            var union = faces[0].boundingBox
            for face in faces.dropFirst() { union = union.union(face.boundingBox) }
            var box = Self.topLeftBox(fromVision: union)
            let expandW = box.width * 0.9
            box = CGRect(
                x: box.minX - expandW / 2,
                y: box.minY - box.height * 0.35,
                width: box.width + expandW,
                height: box.height * 3.0
            )
            subjectBox = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            subjectKind = faces.count > 1 ? "\(faces.count) 张人脸" : "人脸"
        } else if let salient = saliencyRequest.results?.first?.salientObjects,
                  let best = salient
                    .filter({ $0.boundingBox.width * $0.boundingBox.height < 0.9 })
                    .max(by: { $0.confidence < $1.confidence }) {
            subjectBox = Self.topLeftBox(fromVision: best.boundingBox)
            subjectKind = "主体"
        }

        let horizonDegrees = Double(abs((horizonRequest.results?.first?.angle ?? 0) * 180 / .pi))

        guard let subject = subjectBox, subject.width > 0.01, subject.height > 0.01 else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isScanning else { return }
                self.composition = nil
                self.statusText = "没找到明显主体，换个角度或靠近一点"
            }
            return
        }

        let result = Self.makeResult(
            subject: subject, kind: subjectKind, horizonDegrees: horizonDegrees
        )
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isScanning else { return }
            self.composition = result
            self.statusText = result.guidance
        }
    }

    private static func topLeftBox(fromVision box: CGRect) -> CGRect {
        CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
    }

    private static func makeResult(subject: CGRect, kind: String, horizonDegrees: Double) -> CompositionResult {
        let center = CGPoint(x: subject.midX, y: subject.midY)
        // 目标：离主体最近的三分法交点
        let thirds: [CGPoint] = [
            CGPoint(x: 1.0 / 3, y: 1.0 / 3), CGPoint(x: 2.0 / 3, y: 1.0 / 3),
            CGPoint(x: 1.0 / 3, y: 2.0 / 3), CGPoint(x: 2.0 / 3, y: 2.0 / 3)
        ]
        let target = thirds.min(by: {
            hypot($0.x - center.x, $0.y - center.y) < hypot($1.x - center.x, $1.y - center.y)
        }) ?? center

        var targetBox = CGRect(
            x: target.x - subject.width / 2,
            y: target.y - subject.height / 2,
            width: subject.width,
            height: subject.height
        )
        targetBox.origin.x = max(0, min(targetBox.origin.x, 1 - targetBox.width))
        targetBox.origin.y = max(0, min(targetBox.origin.y, 1 - targetBox.height))

        let dx = target.x - center.x   // 主体需要往右挪的量（归一化）
        let dy = target.y - center.y   // 主体需要往下挪的量
        let area = subject.width * subject.height

        var parts: [String] = []
        // 主体往右 = 手机往左转；主体往下 = 手机往上抬
        if dx > 0.04 { parts.append("手机向左转一点") }
        if dx < -0.04 { parts.append("手机向右转一点") }
        if dy > 0.04 { parts.append("手机向上抬一点") }
        if dy < -0.04 { parts.append("手机向下压一点") }
        if horizonDegrees > 2.5 {
            parts.append(String(format: "地平线歪了约 %.0f°，把手机转正", horizonDegrees))
        }
        if area < 0.03 { parts.append("主体太小，靠近一点或放大") }
        if area > 0.65 { parts.append("主体太满，退后一点") }

        let aligned = abs(dx) <= 0.04 && abs(dy) <= 0.04 && horizonDegrees <= 2.5
        let guidance = aligned ? "对齐了，可以拍" : parts.joined(separator: "，")

        var score = 100.0
        score -= Double(hypot(dx, dy)) * 220
        score -= horizonDegrees * 2
        if area < 0.03 { score -= 12 }
        if area > 0.65 { score -= 12 }
        let finalScore = max(0, min(100, Int(score.rounded())))

        return CompositionResult(
            subjectBox: subject,
            targetBox: targetBox,
            guidance: guidance,
            score: finalScore,
            aligned: aligned,
            subjectKind: kind,
            horizonDegrees: horizonDegrees
        )
    }
}

// MARK: - 视频帧回调

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard scanningFlag, !isAnalyzing else { return }
        let now = Date()
        guard now.timeIntervalSince(lastAnalysisTime) > 0.35 else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastAnalysisTime = now
        isAnalyzing = true
        analyze(pixelBuffer: pixelBuffer)
        isAnalyzing = false
    }
}

// MARK: - 拍照回调

extension CameraManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        if let error {
            DispatchQueue.main.async { self.statusText = "拍照失败：\(error.localizedDescription)" }
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            DispatchQueue.main.async { self.statusText = "拍照失败：拿不到照片数据" }
            return
        }
        savePhoto(data: data)
    }
}
