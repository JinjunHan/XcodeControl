// swift-tools-version: 6.2
import PackageDescription

// 核心逻辑的独立测试入口，不启动菜单栏应用，不依赖 Sparkle。
let package = Package(
    name: "XcodeControlCore",
    platforms: [.macOS(.v26)],
    targets: [
        .target(
            name: "XcodeControlCore",
            path: "macOS/XcodeControl/XcodeControl",
            exclude: [
                "App", "Features", "Assets.xcassets", "DesignSystem",
                "Core/Localization/LocalizedModifier.swift", "Core/State/AppState.swift"
            ],
            sources: ["Core", "Models"]
        ),
        .testTarget(name: "XcodeControlCoreTests", dependencies: ["XcodeControlCore"])
    ],
    swiftLanguageModes: [.v5]
)
