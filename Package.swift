// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BangbangZhuyin",
    platforms: [.macOS(.v13)],
    targets: [
        // 選字引擎：注音、詞庫、語言模型、組字狀態機。不依賴 AppKit，方便測試。
        .target(name: "BangbangEngine"),
        // 神經網路模型的 GPU 推論（只有 Apple 晶片）。沒有模型檔時用不到。
        .target(
            name: "BangbangNeural",
            dependencies: ["BangbangEngine"],
            linkerSettings: [.linkedFramework("MetalPerformanceShadersGraph")]
        ),
        // 輸入法本體（InputMethodKit 外殼）。
        .executableTarget(
            name: "BangbangZhuyin",
            dependencies: ["BangbangEngine", "BangbangNeural"],
            linkerSettings: [.linkedFramework("InputMethodKit")]
        ),
        // 開發工具：建語言模型、評測正確率、轉換測試、註冊輸入法。
        .executableTarget(
            name: "bangbang-tool",
            dependencies: ["BangbangEngine", "BangbangNeural"],
            linkerSettings: [.linkedFramework("Carbon")]
        ),
        .testTarget(name: "BangbangEngineTests", dependencies: ["BangbangEngine", "BangbangNeural"]),
    ]
)
