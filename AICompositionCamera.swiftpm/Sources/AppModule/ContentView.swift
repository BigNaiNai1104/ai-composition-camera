import AVFoundation
import SwiftUI
import UIKit

private let accentYellow = Color(red: 1.0, green: 0.78, blue: 0.05)
private let alignGreen = Color(red: 0.2, green: 0.95, blue: 0.45)

struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @State private var focusPoint: CGPoint?
    @State private var pinchBaseZoom: CGFloat = 1.0
    @State private var poseIndex = 0
    @State private var showPose = false
    @State private var showSettings = false
    @State private var showRecompose = false
    @State private var showFilm = false
    @State private var mode = "照片"

    var body: some View {
        ZStack {
            Color.black
            if camera.isAuthorized {
                cameraScreen
            } else {
                permissionView
            }
            if camera.savedFlash {
                Color.white.opacity(0.85).allowsHitTesting(false)
            }
        }
        // 根视图整屏忽略安全区，取景预览才能真正铺满；
        // 控件靠 topBar/bottomBar 的固定内边距避开灵动岛和 Home 条。
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onAppear { camera.start() }
        .onDisappear { camera.stop() }
        .onChange(of: camera.sceneLabel) { _, scene in
            poseIndex = PoseLibrary.recommendedIndex(for: scene)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(camera: camera)
        }
        .sheet(isPresented: $showRecompose) { RecomposeView() }
        .sheet(isPresented: $showFilm) { FilmEditorView() }
    }

    private var cameraScreen: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                // 全屏取景
                if camera.isDemoMode {
                    DemoSceneView(subjectBox: camera.demoSubjectBox)
                        .frame(width: w, height: h).clipped()
                } else {
                    CameraPreview(session: camera.session, manager: camera)
                        .frame(width: w, height: h).clipped()
                }
                if camera.showGrid {
                    GridOverlay().frame(width: w, height: h)
                }
                if let result = camera.composition {
                    CompositionOverlay(result: result, size: CGSize(width: w, height: h),
                                       frameAspect: camera.isDemoMode ? w / h : camera.frameAspect)
                }
                if showPose && camera.isScanning {
                    PoseSilhouetteView(pose: PoseLibrary.poses(for: camera.sceneLabel)[min(poseIndex, 4)])
                        .frame(width: w, height: h).allowsHitTesting(false)
                }
                if let point = focusPoint {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(accentYellow, lineWidth: 1.5)
                        .frame(width: 56, height: 56).position(point)
                }
                // 上下渐变压暗，保证文字可读
                VStack {
                    LinearGradient(colors: [.black.opacity(0.55), .clear],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 130)
                    Spacer()
                    LinearGradient(colors: [.clear, .black.opacity(0.75)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 240)
                }
                .allowsHitTesting(false)

                VStack(spacing: 0) {
                    topBar
                    guidancePill.padding(.top, 8)
                    HStack(alignment: .top) {
                        if !camera.sceneLabel.isEmpty && camera.isScanning {
                            sceneChip
                        }
                        Spacer()
                        if let result = camera.composition {
                            scoreRing(result)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    Spacer()
                    if showPose {
                        poseStrip.padding(.bottom, 10)
                    }
                    if camera.isScanning && !camera.plans.isEmpty {
                        planCards.padding(.bottom, 10)
                    }
                    modeRow
                    zoomCapsule.padding(.top, 8)
                    bottomBar.padding(.top, 10).padding(.bottom, 28)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                focusPoint = location
                camera.focus(at: location)
                if camera.isScanning && w > 0 && h > 0 {
                    // 点击点是满屏预览坐标，换算回视频帧归一化坐标再选主体
                    let framePoint = Self.framePoint(fromPreview: location,
                                                     previewSize: CGSize(width: w, height: h),
                                                     frameAspect: camera.frameAspect)
                    camera.selectSubject(at: framePoint)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { focusPoint = nil }
            }
            .gesture(MagnificationGesture()
                .onChanged { camera.setZoom(pinchBaseZoom * $0) }
                .onEnded { _ in pinchBaseZoom = camera.zoomFactor })
        }
        .ignoresSafeArea()
    }

    /// aspect-fill 下帧的显示尺寸与偏移：帧按比例放大到盖满预览，
    /// 超出部分居中裁掉。框坐标和点击坐标都靠这组参数互换。
    static func displayedFrame(previewSize: CGSize, frameAspect: CGFloat) -> CGRect {
        let pw = previewSize.width
        let ph = previewSize.height
        guard pw > 0, ph > 0, frameAspect > 0 else { return CGRect(origin: .zero, size: previewSize) }
        let displayedW = max(pw, ph * frameAspect)
        let displayedH = max(ph, pw / frameAspect)
        return CGRect(x: (pw - displayedW) / 2, y: (ph - displayedH) / 2,
                      width: displayedW, height: displayedH)
    }

    static func framePoint(fromPreview point: CGPoint, previewSize: CGSize, frameAspect: CGFloat) -> CGPoint {
        let frame = displayedFrame(previewSize: previewSize, frameAspect: frameAspect)
        guard frame.width > 0, frame.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: (point.x - frame.minX) / frame.width,
                       y: (point.y - frame.minY) / frame.height)
    }

    private var topBar: some View {
        HStack {
            Button { camera.showGrid.toggle() } label: {
                Image(systemName: "grid")
                    .foregroundColor(camera.showGrid ? accentYellow : .white)
                    .frame(width: 32, height: 32)
                    .background(Color.black.opacity(0.35), in: Circle())
            }
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "bolt.slash.fill").font(.caption2)
                Text("AI").font(.footnote.bold())
            }
            .foregroundColor(camera.isScanning ? .black : .white)
            .padding(.horizontal, 11).padding(.vertical, 5)
            .background(camera.isScanning ? accentYellow : Color.black.opacity(0.35), in: Capsule())
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "ellipsis")
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.black.opacity(0.35), in: Circle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 54)
    }

    private var guidancePill: some View {
        let aligned = camera.composition?.aligned == true
        return HStack(spacing: 6) {
            if aligned {
                Image(systemName: "checkmark.circle.fill").foregroundColor(alignGreen)
            } else if camera.isCloudAnalyzing {
                ProgressView().tint(accentYellow).scaleEffect(0.8)
            } else {
                Circle().fill(accentYellow).frame(width: 7, height: 7)
            }
            Text(camera.statusText)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 13).padding(.vertical, 7)
        .background(Color.black.opacity(0.55), in: Capsule())
        .overlay(Capsule().stroke(aligned ? alignGreen.opacity(0.7) : Color.white.opacity(0.15), lineWidth: 1))
    }

    private var sceneChip: some View {
        Text("场景 · \(camera.sceneLabel)")
            .font(.caption2.bold()).foregroundColor(.white)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.black.opacity(0.5), in: Capsule())
    }

    private func scoreRing(_ result: CompositionResult) -> some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.25), lineWidth: 3)
            Circle()
                .trim(from: 0, to: CGFloat(result.score) / 100)
                .stroke(result.aligned ? alignGreen : accentYellow,
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 0) {
                Text("\(result.score)").font(.headline.bold())
                Text("构图分").font(.system(size: 8))
            }
            .foregroundColor(.white)
        }
        .frame(width: 48, height: 48)
        .background(Color.black.opacity(0.35), in: Circle())
    }

    private var planCards: some View {
        HStack(spacing: 8) {
            ForEach(Array(camera.plans.enumerated()), id: \.element.id) { index, plan in
                Button { camera.selectPlan(index) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(plan.name).font(.footnote.bold()).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            Spacer()
                            if index == camera.selectedPlanIndex {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(accentYellow).font(.caption)
                            }
                        }
                        Text(plan.note).font(.caption2).foregroundColor(.white.opacity(0.8))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minHeight: 28, alignment: .topLeading)
                        HStack(spacing: 5) {
                            Text("推荐 \(plan.recommendScore)")
                                .font(.caption2.bold()).foregroundColor(alignGreen)
                                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            GeometryReader { g in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.white.opacity(0.2))
                                    Capsule().fill(alignGreen)
                                        .frame(width: g.size.width * CGFloat(plan.recommendScore) / 100)
                                }
                            }
                            .frame(height: 4)
                        }
                    }
                    .foregroundColor(.white)
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.55),
                                in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14)
                        .stroke(index == camera.selectedPlanIndex ? accentYellow : Color.white.opacity(0.15),
                                lineWidth: index == camera.selectedPlanIndex ? 1.6 : 1))
                }
            }
        }
        .padding(.horizontal, 12)
    }

    private var poseStrip: some View {
        let scene = camera.sceneLabel.isEmpty ? "通用场景" : camera.sceneLabel
        let poses = PoseLibrary.poses(for: scene)
        let recommended = PoseLibrary.recommendedIndex(for: scene)
        return VStack(alignment: .leading, spacing: 6) {
            Text("姿势引导 · \(scene)").font(.caption2.bold()).foregroundColor(.white)
            HStack(spacing: 8) {
                ForEach(Array(poses.enumerated()), id: \.offset) { index, pose in
                    Button { poseIndex = index } label: {
                        VStack(spacing: 3) {
                            ZStack {
                                PoseSilhouetteView(pose: pose)
                                    .frame(width: 44, height: 56)
                                if index == recommended {
                                    Text("AI推荐").font(.system(size: 8, weight: .bold))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(accentYellow, in: Capsule())
                                        .offset(y: -26)
                                }
                            }
                            Text(pose.name).font(.system(size: 9)).lineLimit(1)
                        }
                        .foregroundColor(.white)
                        .padding(6)
                        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10)
                            .stroke(index == poseIndex ? accentYellow : Color.white.opacity(0.15),
                                    lineWidth: index == poseIndex ? 1.6 : 1))
                    }
                }
            }
        }
        .padding(.horizontal, 12)
    }

    private var modeRow: some View {
        HStack(spacing: 22) {
            ForEach(["人像", "照片", "视频", "更多"], id: \.self) { item in
                Button {
                    mode = item
                    if item == "人像" {
                        showPose.toggle()
                        if showPose && !camera.isScanning { camera.toggleScanning() }
                    } else if item == "更多" {
                        showRecompose = true
                    }
                } label: {
                    VStack(spacing: 4) {
                        Text(item)
                            .font(.footnote.weight(mode == item ? .bold : .regular))
                            .foregroundColor(mode == item ? .white : .white.opacity(0.65))
                        Capsule()
                            .fill(mode == item ? accentYellow : Color.clear)
                            .frame(width: 18, height: 3)
                    }
                }
            }
        }
    }

    private var zoomCapsule: some View {
        HStack(spacing: 4) {
            ForEach([1.0, 2.0, 3.0, 5.0], id: \.self) { factor in
                Button {
                    pinchBaseZoom = factor
                    camera.setZoom(factor)
                } label: {
                    Text("\(Int(factor))x")
                        .font(.footnote.bold())
                        .foregroundColor(abs(camera.zoomFactor - factor) < 0.1 ? .black : .white)
                        .frame(width: 34, height: 26)
                        .background(abs(camera.zoomFactor - factor) < 0.1 ? accentYellow : Color.clear,
                                    in: Capsule())
                }
            }
        }
        .padding(3)
        .background(Color.black.opacity(0.45), in: Capsule())
    }

    private var bottomBar: some View {
        HStack {
            // 相册缩略图位
            Group {
                if let thumb = camera.lastThumbnail {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo.on.rectangle")
                        .foregroundColor(.white.opacity(0.8))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.white.opacity(0.12))
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .onTapGesture { showFilm = true }
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.5), lineWidth: 1))

            Spacer()
            Button { camera.capturePhoto() } label: {
                ZStack {
                    Circle()
                        .stroke(camera.composition?.aligned == true ? alignGreen : Color.white, lineWidth: 3)
                        .frame(width: 58, height: 58)
                        .shadow(color: camera.composition?.aligned == true ? alignGreen.opacity(0.8) : .clear, radius: 12)
                    Circle().fill(Color.white).frame(width: 48, height: 48)
                }
            }
            Spacer()
            VStack(spacing: 10) {
                Button { camera.toggleScanning() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: camera.isScanning ? "stop.fill" : "wand.and.stars")
                        Text(camera.isScanning ? "停止" : "AI构图").font(.footnote.bold())
                    }
                    .foregroundColor(.black)
                    .padding(.horizontal, 13).padding(.vertical, 8)
                    .background(accentYellow, in: Capsule())
                }
                Button {
                    camera.switchCamera()
                    pinchBaseZoom = 1.0
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .foregroundColor(.white)
                        .frame(width: 32, height: 32)
                        .background(Color.black.opacity(0.4), in: Circle())
                }
            }
            .frame(width: 84)
        }
        .padding(.horizontal, 18)
    }

    private var permissionView: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill").font(.largeTitle).foregroundColor(accentYellow)
            Text(camera.statusText).foregroundColor(.white)
            Button("去设置打开相机权限") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .foregroundColor(accentYellow)
        }
        .padding()
    }
}

// MARK: - 设置（云端视觉模型，可选）

struct SettingsView: View {
    @ObservedObject var camera: CameraManager
    @Environment(\.dismiss) private var dismiss
    @State private var apiKey: String = ""
    @State private var testing = false
    @State private var testResult = ""

    private func testConnection() {
        testing = true
        testResult = ""
        camera.cloudAPIKey = apiKey.trimmingCharacters(in: .whitespaces)
        camera.testCloudConnection { ok, message in
            testing = false
            testResult = message
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("云端视觉模型（可选）") {
                    Picker("服务商", selection: $camera.cloudProvider) {
                        Text("通义千问 VL").tag("qwen")
                        Text("智谱 GLM-4V").tag("zhipu")
                        Text("豆包视觉").tag("doubao")
                    }
                    SecureField("API Key（只存本机）", text: $apiKey)
                    TextField("模型名（留空用默认）", text: $camera.cloudModel)
                        .autocorrectionDisabled()
                    Text("填了 Key 后，点 AI构图会截图发给模型定主体和构图，之后本地跟踪；不填走本地识别。Key 只保存在这台手机，不上传到我们的服务器（我们没有服务器）。")
                        .font(.caption).foregroundColor(.secondary)
                }
                Section("连接测试") {
                    Button(testing ? "测试中…" : "测试连接") { testConnection() }
                        .disabled(testing || apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    if !testResult.isEmpty {
                        Text(testResult).font(.caption)
                            .foregroundColor(testResult.hasPrefix("连接成功") ? .green : .red)
                    }
                }
                Section("关于") {
                    LabeledContent("应用", value: "框定 · AI 构图相机")
                    LabeledContent("版本", value: "1.0")
                    Text("扫描定主体、本地跟踪引导；姿势剪影、相册重构、胶片编辑。云端模型可选，Key 只存本机。")
                        .font(.caption).foregroundColor(.secondary)
                }
                Section {
                    Button("保存") {
                        camera.cloudAPIKey = apiKey.trimmingCharacters(in: .whitespaces)
                        dismiss()
                    }
                    if !camera.cloudAPIKey.isEmpty {
                        Button("清除 Key", role: .destructive) {
                            camera.cloudAPIKey = ""
                            apiKey = ""
                        }
                    }
                }
            }
            .navigationTitle("设置")
            .onAppear { apiKey = camera.cloudAPIKey }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - 取景预览

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let manager: CameraManager

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        manager.previewLayer = view.previewLayer
        manager.applyPreviewOrientation()
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        uiView.previewLayer.videoGravity = .resizeAspectFill
        manager.previewLayer = uiView.previewLayer
        manager.applyPreviewOrientation()
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
        // 注意：previewLayer 就是这个 view 自己的 layer，frame 由 UIKit
        // 按 view 的 frame 维护，不能在 layoutSubviews 里改成 bounds，
        // 那会把预览层挪到父视图左上角、和控件错位留黑边。
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}

// MARK: - 叠加层

struct GridOverlay: View {
    var body: some View {
        GeometryReader { geo in
            Path { path in
                for i in 1...2 {
                    let x = geo.size.width * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: geo.size.height))
                    let y = geo.size.height * CGFloat(i) / 3
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: geo.size.width, y: y))
                }
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.8)
        }
        .allowsHitTesting(false)
    }
}

struct CompositionOverlay: View {
    let result: CompositionResult
    let size: CGSize
    /// 视频帧宽高比。框是帧归一化坐标，预览是 aspect-fill 满屏裁切，
    /// 必须先算帧在屏幕上的实际显示矩形再映射，直接乘预览宽高会拉伸。
    var frameAspect: CGFloat = 0.75

    private func scaled(_ box: CGRect) -> CGRect {
        let frame = ContentView.displayedFrame(previewSize: size, frameAspect: frameAspect)
        return CGRect(
            x: frame.minX + box.minX * frame.width,
            y: frame.minY + box.minY * frame.height,
            width: box.width * frame.width,
            height: box.height * frame.height
        )
    }

    var body: some View {
        let subject = scaled(result.subjectBox)
        let target = scaled(result.targetBox)
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.green, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                .frame(width: target.width, height: target.height)
                .position(x: target.midX, y: target.midY)

            RoundedRectangle(cornerRadius: 10)
                .stroke(result.aligned ? Color.green : Color.yellow, lineWidth: 2.5)
                .frame(width: subject.width, height: subject.height)
                .position(x: subject.midX, y: subject.midY)

            Text(result.aligned ? "主体已对齐" : "主体")
                .font(.caption2.bold())
                .foregroundColor(.black)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(result.aligned ? Color(red: 0.2, green: 0.95, blue: 0.45) : Color(red: 1.0, green: 0.78, blue: 0.05), in: Capsule())
                .position(x: min(max(subject.midX, 34), size.width - 34), y: subject.minY + 13)
            if !result.aligned {
                Text("理想位置")
                    .font(.caption2.bold())
                    .foregroundColor(Color(red: 0.2, green: 0.95, blue: 0.45))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.black.opacity(0.55), in: Capsule())
                    .position(x: min(max(target.minX + 40, 44), size.width - 44), y: target.minY + (abs(target.minY - subject.minY) < 30 ? 36 : 13))
                Path { path in
                    path.move(to: CGPoint(x: subject.midX, y: subject.midY))
                    path.addLine(to: CGPoint(x: target.midX, y: target.midY))
                }
                .stroke(Color.green, style: StrokeStyle(lineWidth: 2, dash: [4, 4]))

                Circle()
                    .fill(Color.green)
                    .frame(width: 10, height: 10)
                    .position(x: target.midX, y: target.midY)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 模拟演示画面

/// 模拟器里没有真摄像头时显示的合成街景：天空、建筑剪影和一个游走的人形主体，
/// 位置与 CameraManager 的 demoSubjectBox 对齐，方便看构图框贴不贴主体。
struct DemoSceneView: View {
    let subjectBox: CGRect

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.55, green: 0.72, blue: 0.92),
                             Color(red: 0.92, green: 0.85, blue: 0.72)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                Circle()
                    .fill(Color.yellow.opacity(0.9))
                    .frame(width: w * 0.16, height: w * 0.16)
                    .position(x: w * 0.8, y: h * 0.16)

                // 建筑剪影
                HStack(alignment: .bottom, spacing: w * 0.02) {
                    ForEach([0.42, 0.58, 0.36, 0.66, 0.48], id: \.self) { ratio in
                        Rectangle()
                            .fill(Color(red: 0.25, green: 0.3, blue: 0.42).opacity(0.85))
                            .frame(width: w * 0.17, height: h * ratio)
                    }
                }
                .frame(width: w, height: h, alignment: .bottom)

                Rectangle()
                    .fill(Color(red: 0.32, green: 0.34, blue: 0.36))
                    .frame(width: w, height: h * 0.14)
                    .position(x: w / 2, y: h * 0.93)

                // 人形主体
                let box = CGRect(
                    x: subjectBox.minX * w,
                    y: subjectBox.minY * h,
                    width: subjectBox.width * w,
                    height: subjectBox.height * h
                )
                VStack(spacing: 0) {
                    Circle()
                        .fill(Color(red: 0.96, green: 0.8, blue: 0.66))
                        .frame(width: box.width * 0.42, height: box.width * 0.42)
                    RoundedRectangle(cornerRadius: box.width * 0.18)
                        .fill(Color(red: 0.85, green: 0.35, blue: 0.3))
                        .frame(width: box.width * 0.72,
                               height: max(box.height - box.width * 0.42, 10))
                }
                .frame(width: box.width, height: box.height)
                .position(x: box.midX, y: box.midY)

                Text("模拟取景 · 非真机画面")
                    .font(.caption.bold())
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.5), in: Capsule())
                    .position(x: w / 2, y: h * 0.06)
            }
        }
        .allowsHitTesting(false)
    }
}


// MARK: - 姿势剪影模板（自己画的简单人形，半透明叠加照着摆）

struct PoseTemplate {
    let name: String
    /// 关节坐标（0...1，原点左上）：头、颈、左肩、右肩、左手、右手、髋、左脚、右脚
    let joints: [CGPoint]

    static let all: [PoseTemplate] = [
        PoseTemplate(name: "站立看远方", joints: [
            CGPoint(x: 0.50, y: 0.22), CGPoint(x: 0.50, y: 0.32),
            CGPoint(x: 0.44, y: 0.34), CGPoint(x: 0.56, y: 0.34),
            CGPoint(x: 0.40, y: 0.55), CGPoint(x: 0.62, y: 0.48),
            CGPoint(x: 0.50, y: 0.58),
            CGPoint(x: 0.44, y: 0.88), CGPoint(x: 0.57, y: 0.88)
        ]),
        PoseTemplate(name: "侧身走", joints: [
            CGPoint(x: 0.52, y: 0.22), CGPoint(x: 0.50, y: 0.32),
            CGPoint(x: 0.47, y: 0.34), CGPoint(x: 0.54, y: 0.34),
            CGPoint(x: 0.38, y: 0.50), CGPoint(x: 0.64, y: 0.52),
            CGPoint(x: 0.50, y: 0.58),
            CGPoint(x: 0.36, y: 0.86), CGPoint(x: 0.63, y: 0.84)
        ]),
        PoseTemplate(name: "举手打招呼", joints: [
            CGPoint(x: 0.50, y: 0.24), CGPoint(x: 0.50, y: 0.34),
            CGPoint(x: 0.44, y: 0.36), CGPoint(x: 0.56, y: 0.36),
            CGPoint(x: 0.38, y: 0.56), CGPoint(x: 0.68, y: 0.18),
            CGPoint(x: 0.50, y: 0.60),
            CGPoint(x: 0.45, y: 0.88), CGPoint(x: 0.56, y: 0.88)
        ]),
        PoseTemplate(name: "坐姿放松", joints: [
            CGPoint(x: 0.50, y: 0.30), CGPoint(x: 0.50, y: 0.40),
            CGPoint(x: 0.44, y: 0.42), CGPoint(x: 0.56, y: 0.42),
            CGPoint(x: 0.36, y: 0.62), CGPoint(x: 0.64, y: 0.62),
            CGPoint(x: 0.50, y: 0.64),
            CGPoint(x: 0.34, y: 0.82), CGPoint(x: 0.66, y: 0.82)
        ])
    ]

    static func recommendedIndex(for scene: String) -> Int {
        switch scene {
        case "海边", "雪山": return 2
        case "街道", "城市夜景": return 1
        case "咖啡厅": return 3
        default: return 0
        }
    }
}

struct PoseSilhouetteView: View {
    let pose: PoseTemplate

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let pts = pose.joints.map { CGPoint(x: $0.x * w, y: $0.y * h) }
            // 骨骼连线：颈-髋、肩-手、髋-脚
            let bones: [(Int, Int)] = [(1, 6), (2, 4), (3, 5), (6, 7), (6, 8), (2, 3)]
            ZStack {
                Path { path in
                    for (a, b) in bones {
                        path.move(to: pts[a])
                        path.addLine(to: pts[b])
                    }
                }
                .stroke(Color.white.opacity(0.35),
                        style: StrokeStyle(lineWidth: w * 0.055, lineCap: .round, lineJoin: .round))
                Circle()
                    .fill(Color.white.opacity(0.35))
                    .frame(width: w * 0.11, height: w * 0.11)
                    .position(pts[0])
            }
        }
    }
}
