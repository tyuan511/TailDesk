// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TailDeskApp",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "TailDesk", targets: ["TailDeskApp"])
    ],
    targets: [
        .systemLibrary(
            name: "CTailDeskCore",
            path: "Sources/CTailDeskCore"
        ),
        .executableTarget(
            name: "TailDeskApp",
            dependencies: ["CTailDeskCore"],
            path: "Sources/TailDeskApp",
            linkerSettings: [
                .unsafeFlags([
                    "-L", "../taildesk-core/target/release",
                    "-L", "../taildesk-core/target/debug",
                ]),
                .linkedLibrary("taildesk_core"),
                .linkedLibrary("iconv"),
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("IOKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Network"),
            ]
        )
    ]
)
