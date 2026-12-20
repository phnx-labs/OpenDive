// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "open-dive-daemon",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "odax",
            path: "Sources/odax",
            linkerSettings: [.linkedFramework("ApplicationServices"), .linkedFramework("AppKit")]
        ),
        .executableTarget(
            name: "OpenDiveApp",
            path: "Sources/OpenDiveApp",
            linkerSettings: [
                .linkedFramework("AppKit"), .linkedFramework("Carbon"),
                .linkedFramework("Speech"), .linkedFramework("AVFoundation"),
            ]
        ),
        .executableTarget(
            name: "odstream",
            path: "Sources/odstream",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"), .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"), .linkedFramework("CoreVideo"),
            ]
        ),
    ]
)
