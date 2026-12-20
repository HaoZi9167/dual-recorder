// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "DualRecorder",
    platforms: [.macOS(.v27)],
    targets: [
        .executableTarget(
            name: "probe",
            path: "Sources/probe",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
        .executableTarget(
            name: "DualRecorder",
            path: "Sources/DualRecorder",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreImage"),
                .linkedFramework("AppKit"),
            ]
        )
    ]
)
