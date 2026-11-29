// swift-tools-version:5.10
import PackageDescription

// Compile floor is macOS 14. The real minimum (your installed macOS version)
// is written into Info.plist by scripts/build.sh, from `sw_vers`.
let package = Package(
    name: "Proof",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Proof",
            path: "Sources/Proof",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("EventKit"),
            ]
        )
    ]
)
