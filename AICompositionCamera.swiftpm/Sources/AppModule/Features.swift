import CoreImage
import CoreImage.CIFilterBuiltins
import Photos
import PhotosUI
import SwiftUI
import UIKit
import Vision

// MARK: - 姿势库：7 场景 × 5 模板，关节坐标全部自绘

struct PoseLibrary {
    static let scenes = ["海边", "街道", "咖啡厅", "公园绿地", "雪山", "城市夜景", "通用场景"]
    private static let names: [String: [String]] = [
        "海边": ["侧身回眸", "迎风张臂", "漫步沙滩", "坐看海浪", "逆光剪影"],
        "街道": ["行走抓拍", "靠墙站立", "回头一笑", "过马路", "橱窗倒影"],
        "咖啡厅": ["托腮看窗", "举杯微笑", "翻书低头", "靠椅侧坐", "望向镜头"],
        "公园绿地": ["草地坐姿", "树下站立", "伸懒腰", "小跑回头", "野餐姿态"],
        "雪山": ["张臂拥抱", "侧身望峰", "蹲身玩雪", "登山杖站", "跳跃抓拍"],
        "城市夜景": ["霓虹侧脸", "靠栏远望", "行走光影", "抬头看楼", "街角站立"],
        "通用场景": ["站立看远方", "侧身走", "举手打招呼", "坐姿放松", "双手插兜"]
    ]
    // 5 套基础骨骼（头颈肩手髋脚），各场景换名+微调站位
    private static let bases: [[CGPoint]] = [
        [CGPoint(x: 0.50, y: 0.22), CGPoint(x: 0.50, y: 0.32), CGPoint(x: 0.44, y: 0.34), CGPoint(x: 0.56, y: 0.34), CGPoint(x: 0.40, y: 0.55), CGPoint(x: 0.62, y: 0.48), CGPoint(x: 0.50, y: 0.58), CGPoint(x: 0.44, y: 0.88), CGPoint(x: 0.57, y: 0.88)],
        [CGPoint(x: 0.52, y: 0.22), CGPoint(x: 0.50, y: 0.32), CGPoint(x: 0.47, y: 0.34), CGPoint(x: 0.54, y: 0.34), CGPoint(x: 0.38, y: 0.50), CGPoint(x: 0.64, y: 0.52), CGPoint(x: 0.50, y: 0.58), CGPoint(x: 0.36, y: 0.86), CGPoint(x: 0.63, y: 0.84)],
        [CGPoint(x: 0.50, y: 0.24), CGPoint(x: 0.50, y: 0.34), CGPoint(x: 0.44, y: 0.36), CGPoint(x: 0.56, y: 0.36), CGPoint(x: 0.38, y: 0.56), CGPoint(x: 0.68, y: 0.18), CGPoint(x: 0.50, y: 0.60), CGPoint(x: 0.45, y: 0.88), CGPoint(x: 0.56, y: 0.88)],
        [CGPoint(x: 0.50, y: 0.30), CGPoint(x: 0.50, y: 0.40), CGPoint(x: 0.44, y: 0.42), CGPoint(x: 0.56, y: 0.42), CGPoint(x: 0.36, y: 0.62), CGPoint(x: 0.64, y: 0.62), CGPoint(x: 0.50, y: 0.64), CGPoint(x: 0.34, y: 0.82), CGPoint(x: 0.66, y: 0.82)],
        [CGPoint(x: 0.50, y: 0.22), CGPoint(x: 0.50, y: 0.32), CGPoint(x: 0.43, y: 0.35), CGPoint(x: 0.57, y: 0.35), CGPoint(x: 0.41, y: 0.52), CGPoint(x: 0.59, y: 0.52), CGPoint(x: 0.50, y: 0.58), CGPoint(x: 0.43, y: 0.88), CGPoint(x: 0.58, y: 0.88)]
    ]
    static func poses(for scene: String) -> [PoseTemplate] {
        let list = names[scene] ?? names["通用场景"]!
        return zip(list, bases).map { PoseTemplate(name: $0.0, joints: $0.1) }
    }
    static func recommendedIndex(for scene: String) -> Int {
        switch scene {
        case "海边", "雪山": return 1
        case "街道", "城市夜景": return 0
        case "咖啡厅", "公园绿地": return 3
        default: return 0
        }
    }
}

// MARK: - 保存到相册

enum PhotoSaver {
    static func save(_ image: UIImage, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { completion(false) }; return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            } completionHandler: { ok, _ in
                DispatchQueue.main.async { completion(ok) }
            }
        }
    }
}

// MARK: - 相册重构

struct RecomposeView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var pickerItem: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var crop: CGRect = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
    @State private var scores: (total: Int, subject: Int, space: Int, layer: Int) = (0, 0, 0, 0)
    @State private var ratio = "原图"
    @State private var showAfter = true
    @State private var savedMsg = ""
    private let ratios = ["原图", "3:2", "1:1", "9:16"]

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                if let image {
                    GeometryReader { geo in
                        let rect = fittedRect(image: image, in: geo.size)
                        ZStack {
                            Image(uiImage: image).resizable()
                                .frame(width: rect.width, height: rect.height)
                                .position(x: rect.midX, y: rect.midY)
                            if showAfter {
                                let c = CGRect(x: rect.minX + crop.minX * rect.width,
                                               y: rect.minY + crop.minY * rect.height,
                                               width: crop.width * rect.width,
                                               height: crop.height * rect.height)
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color(red: 1, green: 0.78, blue: 0.05),
                                            style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                                    .frame(width: c.width, height: c.height)
                                    .position(x: c.midX, y: c.midY)
                                Text("最佳裁剪").font(.caption2.bold()).foregroundColor(.black)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Color(red: 1, green: 0.78, blue: 0.05), in: Capsule())
                                    .position(x: c.midX, y: c.minY + 12)
                            }
                        }
                    }
                    .frame(maxHeight: 420)
                    HStack(spacing: 18) {
                        scoreItem("构图评分", scores.total)
                        scoreItem("主体", scores.subject)
                        scoreItem("留白", scores.space)
                        scoreItem("层次", scores.layer)
                    }
                    Picker("比例", selection: $ratio) {
                        ForEach(ratios, id: \.self) { Text($0).tag($0) }
                    }.pickerStyle(.segmented)
                        .onChange(of: ratio) { _, _ in analyze() }
                    HStack {
                        Button(showAfter ? "看原图" : "看重构") { showAfter.toggle() }
                        Spacer()
                        Text(savedMsg).font(.caption).foregroundColor(.green)
                        Spacer()
                        Button("保存重构照片") { saveCropped() }
                            .font(.headline).foregroundColor(.black)
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(Color(red: 1, green: 0.78, blue: 0.05), in: Capsule())
                    }
                } else {
                    Spacer()
                    Image(systemName: "crop").font(.largeTitle).foregroundColor(.yellow)
                    Text("选一张照片，AI 分析主体给出最佳裁剪").foregroundColor(.secondary)
                    Spacer()
                }
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label(image == nil ? "选择照片" : "换一张", systemImage: "photo.on.rectangle")
                        .font(.headline)
                }
                .onChange(of: pickerItem) { _, item in load(item) }
            }
            .padding()
            .navigationTitle("相册重构")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }

    private func scoreItem(_ name: String, _ value: Int) -> some View {
        VStack(spacing: 2) {
            Text("\(value)").font(.title3.bold()).foregroundColor(.yellow)
            Text(name).font(.caption2).foregroundColor(.secondary)
        }
    }

    private func fittedRect(image: UIImage, in size: CGSize) -> CGRect {
        let scale = min(size.width / image.size.width, size.height / image.size.height)
        let w = image.size.width * scale, h = image.size.height * scale
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    private func load(_ item: PhotosPickerItem?) {
        guard let item else { return }
        Task {
            if let data = try? await item.loadTransferable(type: Data.self),
               let ui = UIImage(data: data) {
                await MainActor.run { image = ui; analyze() }
            }
        }
    }

    /// 本地 Vision 显著性/人脸定主体，按三分法算最佳裁剪（不用 GAIC 模型）
    private func analyze() {
        guard let image, let cg = image.cgImage else { return }
        let faceReq = VNDetectFaceRectanglesRequest()
        let salReq = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try? handler.perform([faceReq, salReq])
        var subject = CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)
        if let face = faceReq.results?.first {
            let b = face.boundingBox
            subject = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
        } else if let best = salReq.results?.first?.salientObjects?
            .max(by: { $0.confidence < $1.confidence }) {
            let b = best.boundingBox
            subject = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
        }
        // 裁剪框：主体放最近三分交点，框尽量大但留呼吸感
        let imgAspect = image.size.width / image.size.height
        var cropAspect = imgAspect
        switch ratio {
        case "3:2": cropAspect = 1.5
        case "1:1": cropAspect = 1
        case "9:16": cropAspect = 9.0 / 16
        default: break
        }
        var w = min(1.0, max(subject.width * 2.2, 0.55))
        var h = w * imgAspect / cropAspect
        if h > 1 { h = 1; w = h * cropAspect / imgAspect }
        let thirds: [CGPoint] = [CGPoint(x: 1/3, y: 1/3), CGPoint(x: 2/3, y: 1/3),
                                 CGPoint(x: 1/3, y: 2/3), CGPoint(x: 2/3, y: 2/3)]
        let anchor = thirds.min(by: {
            hypot($0.x - subject.midX, $0.y - subject.midY) <
            hypot($1.x - subject.midX, $1.y - subject.midY)
        }) ?? CGPoint(x: 0.5, y: 0.5)
        let ox = min(max(subject.midX - anchor.x * w, 0), 1 - w)
        let oy = min(max(subject.midY - anchor.y * h, 0), 1 - h)
        crop = CGRect(x: ox, y: oy, width: w, height: h)
        let subjectScore = min(98, 70 + Int(subject.width * subject.height * 120))
        let spaceScore = min(96, 78 + Int((1 - w * h) * 20))
        let layerScore = min(95, 72 + Int(hypot(subject.midX - 0.5, subject.midY - 0.5) * 40))
        scores = ((subjectScore + spaceScore + layerScore) / 3, subjectScore, spaceScore, layerScore)
    }

    private func saveCropped() {
        guard let image, let cg = image.cgImage else { return }
        let px = CGRect(x: crop.minX * CGFloat(cg.width), y: crop.minY * CGFloat(cg.height),
                        width: crop.width * CGFloat(cg.width), height: crop.height * CGFloat(cg.height))
        guard let cropped = cg.cropping(to: px) else { return }
        PhotoSaver.save(UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)) { ok in
            savedMsg = ok ? "已保存到相册" : "保存失败，检查相册权限"
        }
    }
}

// MARK: - 胶片编辑

struct FilmFilter: Identifiable {
    let id: String
    let name: String
    var saturation: Double
    var contrast: Double
    var brightness: Double
    var temperature: Double // 色温偏移
    var monochrome = false
    static let all: [FilmFilter] = [
        FilmFilter(id: "origin", name: "原生", saturation: 1, contrast: 1, brightness: 0, temperature: 0),
        FilmFilter(id: "hk", name: "港风", saturation: 1.25, contrast: 1.12, brightness: -0.02, temperature: -350),
        FilmFilter(id: "jp", name: "日系", saturation: 0.85, contrast: 0.92, brightness: 0.06, temperature: 250),
        FilmFilter(id: "kodak", name: "柯达", saturation: 1.15, contrast: 1.05, brightness: 0.01, temperature: 450),
        FilmFilter(id: "fuji", name: "富士", saturation: 1.05, contrast: 1.08, brightness: 0, temperature: -200),
        FilmFilter(id: "bw", name: "黑白", saturation: 0, contrast: 1.15, brightness: 0, temperature: 0, monochrome: true),
        FilmFilter(id: "film", name: "电影", saturation: 0.9, contrast: 1.18, brightness: -0.04, temperature: -300)
    ]
}

struct FilmEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var pickerItem: PhotosPickerItem?
    @State private var original: UIImage?
    @State private var rendered: UIImage?
    @State private var filter = FilmFilter.all[0]
    @State private var exposure: Double = 0
    @State private var contrast: Double = 0
    @State private var saturation: Double = 0
    @State private var temperature: Double = 0
    @State private var savedMsg = ""
    private let context = CIContext()

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let rendered {
                    Image(uiImage: rendered).resizable().scaledToFit()
                        .frame(maxHeight: 380).clipShape(RoundedRectangle(cornerRadius: 12))
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(FilmFilter.all) { f in
                                Button { filter = f; render() } label: {
                                    Text(f.name).font(.footnote.bold())
                                        .foregroundColor(filter.id == f.id ? .black : .white)
                                        .padding(.horizontal, 14).padding(.vertical, 8)
                                        .background(filter.id == f.id
                                                    ? Color(red: 1, green: 0.78, blue: 0.05)
                                                    : Color.white.opacity(0.12), in: Capsule())
                                }
                            }
                        }
                    }
                    slider("曝光", $exposure, -1...1)
                    slider("对比", $contrast, -0.5...0.5)
                    slider("饱和", $saturation, -1...1)
                    slider("色温", $temperature, -1000...1000)
                    HStack {
                        Text(savedMsg).font(.caption).foregroundColor(.green)
                        Spacer()
                        Button("导出保存") {
                            PhotoSaver.save(rendered) { ok in
                                savedMsg = ok ? "已保存到相册" : "保存失败，检查相册权限"
                            }
                        }
                        .font(.headline).foregroundColor(.black)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Color(red: 1, green: 0.78, blue: 0.05), in: Capsule())
                    }
                } else {
                    Spacer()
                    Image(systemName: "film").font(.largeTitle).foregroundColor(.yellow)
                    Text("选一张照片套胶片滤镜").foregroundColor(.secondary)
                    Spacer()
                }
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label(original == nil ? "选择照片" : "换一张", systemImage: "photo.on.rectangle")
                        .font(.headline)
                }
                .onChange(of: pickerItem) { _, item in load(item) }
            }
            .padding()
            .navigationTitle("胶片编辑")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }

    private func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(name).font(.caption).frame(width: 36, alignment: .leading)
            Slider(value: value, in: range) { _ in render() }
                .tint(Color(red: 1, green: 0.78, blue: 0.05))
        }
    }

    private func load(_ item: PhotosPickerItem?) {
        guard let item else { return }
        Task {
            if let data = try? await item.loadTransferable(type: Data.self),
               let ui = UIImage(data: data) {
                await MainActor.run { original = ui; render() }
            }
        }
    }

    private func render() {
        guard let original, let cg = original.cgImage else { return }
        var img = CIImage(cgImage: cg)
        let controls = CIFilter.colorControls()
        controls.inputImage = img
        controls.saturation = Float(max(0, filter.saturation + saturation))
        controls.contrast = Float(max(0.2, filter.contrast + contrast))
        controls.brightness = Float(filter.brightness + exposure * 0.25)
        img = controls.outputImage ?? img
        let temp = CIFilter.temperatureAndTint()
        temp.inputImage = img
        temp.neutral = CIVector(x: 6500, y: 0)
        temp.targetNeutral = CIVector(x: CGFloat(6500 + filter.temperature + temperature), y: 0)
        img = temp.outputImage ?? img
        if exposure != 0 {
            let exp = CIFilter.exposureAdjust()
            exp.inputImage = img
            exp.ev = Float(exposure)
            img = exp.outputImage ?? img
        }
        guard let out = context.createCGImage(img, from: img.extent) else { return }
        rendered = UIImage(cgImage: out, scale: original.scale, orientation: original.imageOrientation)
    }
}
