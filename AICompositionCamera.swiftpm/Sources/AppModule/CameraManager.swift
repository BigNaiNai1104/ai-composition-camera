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

struct CompositionPlan: Identifiable, Equatable {
    var id: String
    var name: String
    var targetCenter: CGPoint
    var recommendScore: Int
    var note: String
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
    @Published var sceneLabel = ""
    @Published var plans: [CompositionPlan] = []
    @Published var selectedPlanIndex = 0
    @Published var isCloudAnalyzing = false
    @Published var lastThumbnail: UIImage?
    @Published var cloudProvider: String = UserDefaults.standard.string(forKey: "cloudProvider") ?? "qwen" {
        didSet { UserDefaults.standard.set(cloudProvider, forKey: "cloudProvider") }
    }
    @Published var cloudModel: String = UserDefaults.standard.string(forKey: "cloudModel") ?? "" {
        didSet { UserDefaults.standard.set(cloudModel, forKey: "cloudModel") }
    }
    var cloudAPIKey: String {
        get { UserDefaults.standard.string(forKey: "cloudAPIKey") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "cloudAPIKey") }
    }
    @Published var demoSubjectBox = CGRect(x: 0.33, y: 0.25, width: 0.34, height: 0.5)
    /// 视频帧宽高比（宽/高，竖屏 4:3 约 0.75）。叠加层靠它把帧坐标
    /// 按 aspect-fill 裁切映射到满屏预览坐标，框才不会被拉伸。
    @Published var frameAspect: CGFloat = 0.75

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
    private var trackRequest: VNTrackObjectRequest?
    private let sequenceHandler = VNSequenceRequestHandler()
    private var lockedKind = ""
    private var trackFailCount = 0
    private var sceneVotes: [String] = []
    private var frameCount = 0
    private var plansGeneratedForLock = false
    private var pendingCloudScan = false
    private var pendingTapPoint: CGPoint?
    private var lastTrackedBox: CGRect?
    /// 显示框与跟踪框分离：显示框强平滑+死区，静止时纹丝不动
    private var displayBox: CGRect?
    private var alignedFrozen = false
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

    /// 点按画面选主体：以点击点为中心生成合理大小的框并锁定跟踪。
    /// point 为 0...1 归一化坐标（原点左上）。
    func selectSubject(at point: CGPoint) {
        guard isScanning, !isDemoMode else { return }
        let clamped = CGPoint(x: min(max(point.x, 0.05), 0.95), y: min(max(point.y, 0.05), 0.95))
        analysisQueue.async { [weak self] in
            self?.pendingTapPoint = clamped
        }
        statusText = "已点选主体，正在锁定…"
    }

    func toggleScanning() {
        isScanning.toggle()
        scanningFlag = isScanning
        if isScanning {
            trackRequest = nil; trackFailCount = 0; lastTrackedBox = nil; displayBox = nil; alignedFrozen = false
            plans = []; plansGeneratedForLock = false
            pendingCloudScan = !cloudAPIKey.isEmpty && !isDemoMode
            statusText = pendingCloudScan ? "正在分析构图…" : "正在找主体…"
        } else {
            composition = nil
            plans = []; plansGeneratedForLock = false
            trackRequest = nil; trackFailCount = 0; lastTrackedBox = nil; displayBox = nil; alignedFrozen = false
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
                        if let img = UIImage(data: data) { self.lastThumbnail = img }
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

    // MARK: - 构图分析（检测一次 + 跟踪锁定，学 BuNanYou 的稳定思路，代码自写）

    private func analyze(pixelBuffer: CVPixelBuffer) {
        frameCount += 1
        let bufferW = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let bufferH = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        if bufferW > 0, bufferH > 0 {
            let aspect = bufferW / bufferH
            if abs(aspect - frameAspect) > 0.01 {
                DispatchQueue.main.async { [weak self] in self?.frameAspect = aspect }
            }
        }
        if pendingCloudScan {
            pendingCloudScan = false
            cloudScan(pixelBuffer: pixelBuffer)
            return
        }
        // 场景分类：每 4 帧一次，多帧投票去抖
        if frameCount % 4 == 0 { classifyScene(pixelBuffer: pixelBuffer) }

        // 地平线每帧测（便宜）
        let horizonRequest = VNDetectHorizonRequest()
        try? VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
            .perform([horizonRequest])
        let horizonDegrees = Double(abs((horizonRequest.results?.first?.angle ?? 0) * 180 / .pi))

        if let tap = pendingTapPoint {
            pendingTapPoint = nil
            // 帧归一化坐标里 h = w * frameAspect 时，屏幕上正好是正方形；
            // 再乘 1.35 给主体留一点纵向余量，避免点选框成竖长条。
            let w: CGFloat = 0.30
            let h: CGFloat = min(0.50, w * frameAspect * 1.35)
            let topLeft = CGRect(
                x: min(max(tap.x - w / 2, 0), 1 - w),
                y: min(max(tap.y - h / 2, 0), 1 - h),
                width: w, height: h
            )
            let visionBox = CGRect(x: topLeft.minX, y: 1 - topLeft.maxY, width: w, height: h)
            let observation = VNDetectedObjectObservation(boundingBox: visionBox)
            let request = VNTrackObjectRequest(detectedObjectObservation: observation)
            request.trackingLevel = .accurate
            trackRequest = request
            lockedKind = "点选主体"
            trackFailCount = 0
            lastTrackedBox = topLeft
            displayBox = nil; alignedFrozen = false
            plansGeneratedForLock = false
            publish(subject: topLeft, kind: lockedKind, horizonDegrees: horizonDegrees)
            return
        }

        if let request = trackRequest {
            // 已锁定：只跟踪，不重新猜主体
            do {
                try sequenceHandler.perform([request], on: pixelBuffer, orientation: .up)
            } catch {
                trackLost()
                return
            }
            guard let obs = request.results?.first as? VNDetectedObjectObservation,
                  obs.confidence > 0.3 else {
                trackFailCount += 1
                if trackFailCount >= 3 { trackLost() }
                return
            }
            trackFailCount = 0
            let box = Self.topLeftBox(fromVision: obs.boundingBox)
            lastTrackedBox = box
            // 显示框防抖：VNTrackObjectRequest 静止时也有像素级噪声，
            // 强平滑+死区+低置信冻结+对齐冻结，目标不动框就不动。
            guard let shown = displayBox else {
                displayBox = box
                publish(subject: box, kind: lockedKind, horizonDegrees: horizonDegrees)
                return
            }
            let centerMove = hypot(box.midX - shown.midX, box.midY - shown.midY)
            // 置信度低：冻结显示不跟噪声（跟踪内部仍更新）
            if obs.confidence < 0.5 && centerMove < 0.05 { return }
            // 对齐冻结：对齐后偏移不超过 0.03 不动框
            if alignedFrozen && centerMove <= 0.03 { return }
            if centerMove > 0.03 { alignedFrozen = false }
            // 死区：微小移动/尺寸变化视为噪声，不更新显示
            let sizeChange = max(abs(box.width - shown.width), abs(box.height - shown.height))
            if centerMove < 0.004 && sizeChange < 0.01 { return }
            // EMA 强平滑；大位移（真移动）加快跟随避免拖影
            let a: CGFloat = centerMove > 0.06 ? 0.5 : 0.15
            let smoothed = CGRect(
                x: shown.minX + (box.minX - shown.minX) * a,
                y: shown.minY + (box.minY - shown.minY) * a,
                width: shown.width + (box.width - shown.width) * a,
                height: shown.height + (box.height - shown.height) * a
            )
            displayBox = smoothed
            publish(subject: smoothed, kind: lockedKind, horizonDegrees: horizonDegrees)
            return
        }

        // 未锁定：检测一次定主体（人脸优先，显著性兜底）
        let faceRequest = VNDetectFaceRectanglesRequest()
        let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do { try handler.perform([faceRequest, saliencyRequest]) } catch { return }

        var visionBox: CGRect?
        var kind = "主体"
        if let faces = faceRequest.results, !faces.isEmpty {
            var union = faces[0].boundingBox
            for face in faces.dropFirst() { union = union.union(face.boundingBox) }
            // Vision 坐标原点左下：往下扩上半身 = minY 减小
            let expandW = union.width * 0.9
            visionBox = CGRect(
                x: union.minX - expandW / 2,
                y: union.minY - union.height * 2.0,
                width: union.width + expandW,
                height: union.height * 3.0
            ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            kind = faces.count > 1 ? "\(faces.count) 张人脸" : "人脸"
        } else if let salient = saliencyRequest.results?.first?.salientObjects,
                  let best = salient
                    .filter({ $0.boundingBox.width * $0.boundingBox.height <= 0.55 && $0.boundingBox.width <= 0.85 })
                    .max(by: { $0.confidence < $1.confidence }) {
            visionBox = best.boundingBox
        }

        guard let box = visionBox, box.width > 0.02, box.height > 0.02 else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isScanning else { return }
                self.statusText = "没找到明确主体，靠近一点或点选主体"
            }
            return
        }
        // 锁定：之后逐帧跟踪这个框
        let observation = VNDetectedObjectObservation(boundingBox: box)
        let request = VNTrackObjectRequest(detectedObjectObservation: observation)
        request.trackingLevel = .accurate
        trackRequest = request
        lockedKind = kind
        trackFailCount = 0
        lastTrackedBox = Self.topLeftBox(fromVision: box)
        displayBox = nil; alignedFrozen = false
        publish(subject: Self.topLeftBox(fromVision: box), kind: kind, horizonDegrees: horizonDegrees)
    }

    private func trackLost() {
        trackRequest = nil
        trackFailCount = 0
        lastTrackedBox = nil
        displayBox = nil
        alignedFrozen = false
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.composition = nil
            self.isScanning = false
            self.scanningFlag = false
            self.statusText = "跟丢了，点「AI 构图」重新扫描"
        }
    }

    func selectPlan(_ index: Int) {
        guard plans.indices.contains(index) else { return }
        selectedPlanIndex = index
        if let current = composition {
            publish(subject: current.subjectBox, kind: current.subjectKind, horizonDegrees: current.horizonDegrees)
        }
    }

    /// 主体/目标框上限：宽 45%、高 50%（帧归一化坐标），绕中心等比缩放。
    /// 必须等比：宽高分别截断会把横向主体（一碗面）压成竖长条。
    static func clampedBox(_ box: CGRect) -> CGRect {
        let maxW: CGFloat = 0.45
        let maxH: CGFloat = 0.50
        var w = max(box.width, 0.01)
        var h = max(box.height, 0.01)
        let scale = min(1, maxW / w, maxH / h)
        w *= scale
        h *= scale
        // 太小的框等比放大到可看清，但不超过上限
        let minSide: CGFloat = 0.10
        if max(w, h) < minSide {
            let up = min(minSide / max(w, h), maxW / w, maxH / h)
            w *= up
            h *= up
        }
        let cx = min(max(box.midX, w / 2), 1 - w / 2)
        let cy = min(max(box.midY, h / 2), 1 - h / 2)
        return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    }

    private func publish(subject rawSubject: CGRect, kind: String, horizonDegrees: Double) {
        let subject = Self.clampedBox(rawSubject)
        if !plansGeneratedForLock {
            plansGeneratedForLock = true
            let generated = Self.makePlans(subject: subject)
            DispatchQueue.main.async { [weak self] in
                self?.plans = generated
                self?.selectedPlanIndex = 0
            }
        }
        let target = plans.indices.contains(selectedPlanIndex) ? plans[selectedPlanIndex].targetCenter : nil
        let result = Self.makeResult(subject: subject, kind: kind, horizonDegrees: horizonDegrees, targetOverride: target)
        if result.aligned { alignedFrozen = true }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isScanning else { return }
            self.composition = result
            self.statusText = result.guidance
        }
    }

    // MARK: - 云端视觉模型（可选，Key 只存本机）

    private func cloudEndpoint() -> (url: String, model: String) {
        switch cloudProvider {
        case "zhipu":
            return ("https://open.bigmodel.cn/api/paas/v4/chat/completions",
                    cloudModel.isEmpty ? "glm-4v-flash" : cloudModel)
        case "doubao":
            return ("https://ark.cn-beijing.volces.com/api/v3/chat/completions",
                    cloudModel.isEmpty ? "doubao-1.5-vision-pro-32k-250115" : cloudModel)
        default:
            return ("https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions",
                    cloudModel.isEmpty ? "qwen-vl-max" : cloudModel)
        }
    }

    /// 设置页测试连接：发一条最小请求验证 Key 与模型可用
    func testCloudConnection(completion: @escaping (Bool, String) -> Void) {
        let (endpoint, model) = cloudEndpoint()
        guard let url = URL(string: endpoint), !cloudAPIKey.isEmpty else {
            completion(false, "先填 API Key"); return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(cloudAPIKey)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = ["model": model,
                                   "messages": [["role": "user", "content": "ping"]],
                                   "max_tokens": 1]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: request) { _, response, error in
            DispatchQueue.main.async {
                if let error {
                    completion(false, "连接失败：\(error.localizedDescription)")
                } else if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    completion(true, "连接成功，模型 \(model) 可用")
                } else if let http = response as? HTTPURLResponse {
                    completion(false, "连接失败：HTTP \(http.statusCode)，检查 Key 和模型名")
                } else {
                    completion(false, "连接失败：无响应")
                }
            }
        }.resume()
    }

    /// 截图发云端视觉模型拿主体框，之后本地跟踪。失败自动回退本地检测。
    private func cloudScan(pixelBuffer: CVPixelBuffer) {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let context = CIContext()
        guard let cg = context.createCGImage(ciImage, from: ciImage.extent) else { return }
        let image = UIImage(cgImage: cg)
        let maxSide: CGFloat = 768
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let resized = UIGraphicsImageRenderer(size: size).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let jpeg = resized.jpegData(compressionQuality: 0.7) else { return }
        let (endpoint, model) = cloudEndpoint()
        guard let url = URL(string: endpoint) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(cloudAPIKey)", forHTTPHeaderField: "Authorization")
        let prompt = "分析这张取景图，只返回JSON，不要其他文字：{\"subject\":{\"x\":0.0,\"y\":0.0,\"w\":0.0,\"h\":0.0},\"kind\":\"主体类型\",\"advice\":\"一句构图建议\"}。subject是主体框，坐标0到1，原点左上角。"
        let body: [String: Any] = [
            "model": model,
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"]],
                    ["type": "text", "text": prompt]
                ]
            ]]
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        DispatchQueue.main.async { [weak self] in self?.isCloudAnalyzing = true }
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let self else { return }
            DispatchQueue.main.async { self.isCloudAnalyzing = false }
            guard let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = root["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let content = message["content"] as? String,
                  let box = Self.parseCloudBox(content) else {
                DispatchQueue.main.async { self.statusText = "云端没返回，已切本地识别" }
                return
            }
            // 云端框（左上原点）转 Vision 框（左下原点）后锁定跟踪
            let visionBox = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
            self.analysisQueue.async {
                let observation = VNDetectedObjectObservation(boundingBox: visionBox)
                let track = VNTrackObjectRequest(detectedObjectObservation: observation)
                track.trackingLevel = .accurate
                self.trackRequest = track
                self.lockedKind = "云端主体"
                self.trackFailCount = 0
                self.lastTrackedBox = box
                self.publish(subject: box, kind: "云端主体", horizonDegrees: 0)
            }
        }.resume()
    }

    private static func parseCloudBox(_ text: String) -> CGRect? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              let data = String(text[start...end]).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let subject = obj["subject"] as? [String: Any],
              let x = (subject["x"] as? NSNumber)?.doubleValue,
              let y = (subject["y"] as? NSNumber)?.doubleValue,
              let w = (subject["w"] as? NSNumber)?.doubleValue,
              let h = (subject["h"] as? NSNumber)?.doubleValue,
              w > 0.02, h > 0.02 else { return nil }
        // 不在这里分别截断宽高（会拉伸），等比钳制统一在 clampedBox 做
        return CGRect(x: max(0, min(x, 0.98)), y: max(0, min(y, 0.98)),
                      width: min(w, 1), height: min(h, 1))
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    // MARK: - 场景识别（多帧投票去抖）

    private func classifyScene(pixelBuffer: CVPixelBuffer) {
        let request = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        guard (try? handler.perform([request])) != nil,
              let top = request.results?.first, top.confidence > 0.08 else { return }
        let label = Self.sceneCategory(for: top.identifier)
        sceneVotes.append(label)
        if sceneVotes.count > 5 { sceneVotes.removeFirst(sceneVotes.count - 5) }
        // 5 帧窗口多数、至少 2 票才认
        let counts = Dictionary(grouping: sceneVotes, by: { $0 }).mapValues(\.count)
        guard let winner = counts.max(by: { $0.value < $1.value }), winner.value >= 2 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sceneLabel != winner.key else { return }
            self.sceneLabel = winner.key
        }
    }

    private static func sceneCategory(for identifier: String) -> String {
        let id = identifier.lowercased()
        if id.contains("beach") || id.contains("coast") || id.contains("ocean") || id.contains("sea") || id.contains("lake") {
            return "海边"
        }
        if id.contains("cafe") || id.contains("coffee") || id.contains("restaurant") || id.contains("bar") {
            return "咖啡厅"
        }
        if id.contains("park") || id.contains("garden") || id.contains("forest") || id.contains("grass") || id.contains("tree") {
            return "公园绿地"
        }
        if id.contains("mountain") || id.contains("snow") || id.contains("alpine") {
            return "雪山"
        }
        if id.contains("night") || id.contains("cityscape") {
            return "城市夜景"
        }
        if id.contains("street") || id.contains("building") || id.contains("urban") || id.contains("city") {
            return "街道"
        }
        return "通用场景"
    }

    private static func topLeftBox(fromVision box: CGRect) -> CGRect {
        CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
    }

    private static func makePlans(subject: CGRect) -> [CompositionPlan] {
        let center = CGPoint(x: subject.midX, y: subject.midY)
        let thirds: [CGPoint] = [
            CGPoint(x: 1.0 / 3, y: 1.0 / 3), CGPoint(x: 2.0 / 3, y: 1.0 / 3),
            CGPoint(x: 1.0 / 3, y: 2.0 / 3), CGPoint(x: 2.0 / 3, y: 2.0 / 3)
        ]
        let nearestThird = thirds.min(by: {
            hypot($0.x - center.x, $0.y - center.y) < hypot($1.x - center.x, $1.y - center.y)
        }) ?? center
        func score(_ t: CGPoint, bonus: Int) -> Int {
            max(55, min(98, 96 - Int(hypot(t.x - center.x, t.y - center.y) * 90) + bonus))
        }
        let leading = CGPoint(x: center.x < 0.5 ? 2.0 / 3 : 1.0 / 3, y: 0.55)
        let frame = CGPoint(x: 0.5, y: 0.45)
        return [
            CompositionPlan(id: "thirds", name: "三分法", targetCenter: nearestThird, recommendScore: score(nearestThird, bonus: 4), note: "主体落在三分交点"),
            CompositionPlan(id: "leading", name: "引导线", targetCenter: leading, recommendScore: score(leading, bonus: 0), note: "给视线留出延伸方向"),
            CompositionPlan(id: "frame", name: "框架构图", targetCenter: frame, recommendScore: score(frame, bonus: -3), note: "主体居中突出层次")
        ]
    }

    private static func makeResult(subject: CGRect, kind: String, horizonDegrees: Double, targetOverride: CGPoint? = nil) -> CompositionResult {
        let center = CGPoint(x: subject.midX, y: subject.midY)
        let thirds: [CGPoint] = [
            CGPoint(x: 1.0 / 3, y: 1.0 / 3), CGPoint(x: 2.0 / 3, y: 1.0 / 3),
            CGPoint(x: 1.0 / 3, y: 2.0 / 3), CGPoint(x: 2.0 / 3, y: 2.0 / 3)
        ]
        let target = targetOverride ?? thirds.min(by: {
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

        let dx = target.x - center.x
        let dy = target.y - center.y
        let area = subject.width * subject.height
        let aligned = abs(dx) <= 0.04 && abs(dy) <= 0.04 && horizonDegrees <= 2.5

        // 引导一次只给一条：水平歪 > 方向 > 大小
        let guidance: String
        if aligned {
            guidance = "对齐了，可以拍"
        } else if horizonDegrees > 2.5 {
            guidance = String(format: "地平线歪了约 %.0f°，把手机转正", horizonDegrees)
        } else if abs(dx) > 0.04 && abs(dx) >= abs(dy) {
            guidance = dx > 0 ? "手机向左转一点" : "手机向右转一点"
        } else if abs(dy) > 0.04 {
            guidance = dy > 0 ? "手机向上抬一点" : "手机向下压一点"
        } else if area < 0.03 {
            guidance = "主体太小，靠近一点或放大"
        } else if area > 0.65 {
            guidance = "主体太满，退后一点"
        } else {
            guidance = "差不多了，稳住拍"
        }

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
        guard now.timeIntervalSince(lastAnalysisTime) > 0.25 else { return }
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
