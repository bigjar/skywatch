// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SkywatchApp",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "SkywatchApp", targets: ["SkywatchApp"])
    ],
    targets: [
        .executableTarget(
            name: "SkywatchApp",
            path: "Sources/SkywatchApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreImage"),
                .linkedFramework("QuartzCore")
            ]
        )
    ]
)
