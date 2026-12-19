// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SwiftProtoBench",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "SwiftProtoBench",
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("CryptoKit"),
            ]
        ),
        .executableTarget(
            name: "TailLinkV2Bench",
            linkerSettings: [
                .linkedFramework("CryptoKit"),
            ]
        ),
    ]
)
