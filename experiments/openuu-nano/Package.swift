// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "OpenUUNano",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "OpenUUNano", targets: ["OpenUUNano"])
    ],
    targets: [
        .target(
            name: "CNanoWire",
            path: "Sources/CNanoWire",
            publicHeadersPath: "include",
            cSettings: [
                .define("_DARWIN_C_SOURCE")
            ]
        ),
        .executableTarget(
            name: "OpenUUNano",
            dependencies: ["CNanoWire"],
            path: "Sources/OpenUUNano",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Network"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox")
            ]
        ),
        .testTarget(
            name: "OpenUUNanoTests",
            dependencies: ["CNanoWire"],
            path: "Tests/OpenUUNanoTests"
        )
    ],
    cLanguageStandard: .c11
)
