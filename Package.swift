// swift-tools-version: 5.9
import PackageDescription
import Foundation

// FreeRDP 3 install prefix (Homebrew by default). Override with FREERDP_PREFIX.
let freerdpPrefix = ProcessInfo.processInfo.environment["FREERDP_PREFIX"] ?? "/opt/homebrew/opt/freerdp"
// LibVNCClient install prefix (Homebrew libvncserver by default). Override with LIBVNC_PREFIX.
let libvncPrefix = ProcessInfo.processInfo.environment["LIBVNC_PREFIX"] ?? "/opt/homebrew/opt/libvncserver"

let package = Package(
    name: "mRemoteNGmac",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/krzyzanowskim/CryptoSwift.git", from: "1.8.0"),
        // Terminal emulator for SSH tabs. 1.99.x is the run-up to 2.0, so stay on 1.20.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", .upToNextMinor(from: "1.20.0"))
    ],
    targets: [
        .target(
            name: "CFreeRDPBridge",
            path: "Sources/CFreeRDPBridge",
            cSettings: [
                .unsafeFlags([
                    "-I\(freerdpPrefix)/include/freerdp3",
                    "-I\(freerdpPrefix)/include/winpr3",
                ])
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(freerdpPrefix)/lib"]),
                .linkedLibrary("freerdp-client3"),
                .linkedLibrary("freerdp3"),
                .linkedLibrary("winpr3"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .target(
            name: "CVNCBridge",
            path: "Sources/CVNCBridge",
            cSettings: [
                .unsafeFlags(["-I\(libvncPrefix)/include"])
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(libvncPrefix)/lib"]),
                .linkedLibrary("vncclient"),
                .linkedFramework("IOSurface"),
                .linkedFramework("CoreGraphics"),
            ]
        ),
        .executableTarget(
            name: "mRemoteNGmac",
            dependencies: [
                "CryptoSwift",
                "CFreeRDPBridge",
                "CVNCBridge",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            path: "Sources/mRemoteNGmac"
        )
    ]
)
