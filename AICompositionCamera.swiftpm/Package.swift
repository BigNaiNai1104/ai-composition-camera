// swift-tools-version: 5.9
import PackageDescription
import AppleProductTypes

let package = Package(
    name: "AICompositionCamera",
    platforms: [
        .iOS("17.0")
    ],
    products: [
        .iOSApplication(
            name: "AI构图相机",
            targets: ["AppModule"],
            bundleIdentifier: "com.kangkang.aicompositioncamera",
            displayVersion: "0.3",
            bundleVersion: "2",
            appIcon: .placeholder(icon: .camera),
            accentColor: .presetColor(.yellow),
            supportedDeviceFamilies: [
                .phone
            ],
            supportedInterfaceOrientations: [
                .portrait
            ],
            capabilities: [
                .camera(purposeString: "用相机取景拍照，并用苹果 Vision 在手机本地识别主体给出构图引导。"),
                .photoLibrary(purposeString: "把你拍的照片保存到系统相册。")
            ]
        )
    ],
    targets: [
        .executableTarget(
            name: "AppModule",
            path: "Sources/AppModule"
        )
    ]
)
