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
        .executableTarget(
            name: "TailDeskApp",
            path: "Sources/TailDeskApp",
            linkerSettings: [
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
                .linkedFramework("CoreImage"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("GameController"),
            ]
        )
    ]
)
