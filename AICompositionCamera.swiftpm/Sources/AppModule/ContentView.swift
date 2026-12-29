import AVFoundation
import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @State private var focusPoint: CGPoint?
    @State private var pinchBaseZoom: CGFloat = 1.0
    @State private var poseIndex = 0
    @State private var showPose = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if camera.isAuthorized {
                VStack(spacing: 0) {
                    previewArea
                    controls
                }
            } else {
                permissionView
            }

            if camera.savedFlash {
                Color.white.opacity(0.85).ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { camera.start() }
        .onChange(of: camera.sceneLabel) { _, scene in
            poseIndex = PoseTemplate.recommendedIndex(for: scene)
        }
        .onDisappear { camera.stop() }
    }

    // MARK: - 取景区

    private var previewArea: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let height = min(width * 4 / 3, geo.size.height)
            ZStack {
                if camera.isDemoMode {
                    DemoSceneView(subjectBox: camera.demoSubjectBox)
                        .frame(width: width, height: height)
                        .clipped()
                } else {
                    CameraPreview(session: camera.session, manager: camera)
                        .frame(width: width, height: height)
                        .clipped()
                }

                if camera.showGrid {
                    GridOverlay()
                        .frame(width: width, height: height)
                }

                if let result = camera.composition {
                    CompositionOverlay(result: result, size: CGSize(width: width, height: height))
                }

                if showPose && camera.isScanning {
                    PoseSilhouetteView(pose: PoseTemplate.all[poseIndex])
                        .frame(width: width, height: height)
                        .allowsHitTesting(false)
                }

                if let point = focusPoint {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.yellow, lineWidth: 1.5)
                        .frame(width: 72, height: 72)
                        .position(point)
                }

                VStack {
                    guidancePill
                    if !camera.sceneLabel.isEmpty {
                        Text("场景 · \(camera.sceneLabel) · 姿势 \(PoseTemplate.all[poseIndex].name)")
                            .font(.caption.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.5), in: Capsule())
                            .padding(.top, 6)
                    }
                    Spacer()
                    HStack {
                        if let result = camera.composition {
                            scoreBadge(result)
                        }
                        Spacer()
                        zoomButtons
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }
                .frame(width: width, height: height)
            }
            .frame(width: width, height: height)
            .contentShape(Rectangle())
            .onTapGesture { location in
                focusPoint = location
                camera.focus(at: location)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    focusPoint = nil
                }
            }
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        camera.setZoom(pinchBaseZoom * value)
                    }
                    .onEnded { _ in
                        pinchBaseZoom = camera.zoomFactor
                    }
            )
        }
        .frame(maxWidth: .infinity)
        .frame(height: UIScreen.main.bounds.width * 4 / 3)
    }

    private var guidancePill: some View {
        Text(camera.statusText)
            .font(.subheadline.weight(.medium))
            .foregroundColor(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.55), in: Capsule())
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 320)
            .padding(.top, 12)
    }

    private func scoreBadge(_ result: CompositionResult) -> some View {
        VStack(spacing: 0) {
            Text("\(result.score)")
                .font(.title3.bold())
            Text(result.subjectKind)
                .font(.caption2)
        }
        .foregroundColor(result.aligned ? .green : .yellow)
        .frame(width: 56, height: 56)
        .background(Color.black.opacity(0.55), in: Circle())
    }

    private var zoomButtons: some View {
        HStack(spacing: 6) {
            ForEach([1.0, 2.0, 3.0], id: \.self) { factor in
                Button {
                    pinchBaseZoom = factor
                    camera.setZoom(factor)
                } label: {
                    Text("\(Int(factor))×")
                        .font(.footnote.bold())
                        .foregroundColor(abs(camera.zoomFactor - factor) < 0.1 ? .yellow : .white)
                        .frame(width: 38, height: 38)
                        .background(Color.black.opacity(0.55), in: Circle())
                }
            }
        }
    }

    // MARK: - 控制区

    private var controls: some View {
        VStack(spacing: 14) {
            HStack {
                Button {
                    camera.showGrid.toggle()
                } label: {
                    Image(systemName: "grid")
                        .font(.title3)
                        .foregroundColor(camera.showGrid ? .yellow : .gray)
                        .frame(width: 52, height: 52)
                }

                Spacer()

                Button {
                    camera.toggleScanning()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: camera.isScanning ? "stop.circle.fill" : "sparkles")
                        Text(camera.isScanning ? "停止引导" : "AI 构图")
                            .font(.headline)
                    }
                    .foregroundColor(camera.isScanning ? .black : .yellow)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(
                        camera.isScanning ? Color.yellow : Color.white.opacity(0.14),
                        in: Capsule()
                    )
                }

                Spacer()

                Button {
                    poseIndex = (poseIndex + 1) % PoseTemplate.all.count
                    showPose = true
                } label: {
                    Image(systemName: "figure.stand")
                        .font(.title3)
                        .foregroundColor(.white)
                        .frame(width: 52, height: 52)
                }

                Button {
                    camera.switchCamera()
                    pinchBaseZoom = 1.0
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .font(.title3)
                        .foregroundColor(.white)
                        .frame(width: 52, height: 52)
                }
            }
            .padding(.horizontal, 20)

            Button {
                camera.capturePhoto()
            } label: {
                ZStack {
                    Circle()
                        .stroke(camera.composition?.aligned == true ? Color.green : Color.white,
                                lineWidth: 4)
                        .frame(width: 76, height: 76)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 64, height: 64)
                }
            }
            .padding(.bottom, 8)

            Text("黄框是现在的主体，绿虚线框是建议位置，快门变绿就是对齐了")
                .font(.caption)
                .foregroundColor(.gray)
                .padding(.bottom, 10)
        }
        .padding(.top, 16)
    }

    private var permissionView: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill")
                .font(.largeTitle)
                .foregroundColor(.yellow)
            Text(camera.statusText)
                .foregroundColor(.white)
            Button("去设置打开相机权限") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .foregroundColor(.yellow)
        }
        .padding()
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
        manager.previewLayer = uiView.previewLayer
        manager.applyPreviewOrientation()
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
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

    private func scaled(_ box: CGRect) -> CGRect {
        CGRect(
            x: box.minX * size.width,
            y: box.minY * size.height,
            width: box.width * size.width,
            height: box.height * size.height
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

            if !result.aligned {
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
