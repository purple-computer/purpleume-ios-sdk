// swift-tools-version:5.9
import PackageDescription

// WebRTC binary: https://github.com/webrtc-sdk/Specs, tag 144.7559.15 (Chromium M144, branch 7559).
// The same M number is used by the Android SDK (io.github.webrtc-sdk:android:144.7559.15).
// Keep the version exact: the adapter layer was written against the headers of this release.
// The binary is referenced directly (url + checksum, copied from the Specs manifest at that tag)
// instead of depending on the Specs package: its manifest declares .visionOS(.v26) under
// swift-tools-version 5.9, which current Swift toolchains refuse to load.
let package = Package(
    name: "PurpleumeRTC",
    // SwiftPM has no per-target platform list. macOS is declared only so that the pure-logic
    // target (PurpleumeCore) and its tests run with `swift test` on a Mac without a simulator.
    // PurpleumeRTC compiles to an empty module on macOS: every source file is wrapped in
    // `#if os(iOS)` and the WebRTC product is only linked on iOS.
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
    ],
    products: [
        .library(name: "PurpleumeRTC", targets: ["PurpleumeRTC"]),
        .library(name: "PurpleumeCore", targets: ["PurpleumeCore"]),
    ],
    targets: [
        .binaryTarget(
            name: "WebRTC",
            url: "https://github.com/webrtc-sdk/Specs/releases/download/144.7559.15/WebRTC.xcframework.zip",
            checksum: "a17a6688e208255b70381926110526593ba626e033cf88c9ed4a7b618f98eb8a"
        ),
        .target(
            name: "PurpleumeCore",
            path: "Sources/PurpleumeCore"
        ),
        .target(
            name: "PurpleumeRTC",
            dependencies: [
                "PurpleumeCore",
                .target(name: "WebRTC", condition: .when(platforms: [.iOS])),
            ],
            path: "Sources/PurpleumeRTC"
        ),
        .testTarget(
            name: "PurpleumeCoreTests",
            dependencies: ["PurpleumeCore"],
            path: "Tests/PurpleumeCoreTests",
            // Fixtures: examples of docs/protocol.md. Vectors: copies of shared test vectors
            // (edge_placement_vectors.json from sdk/go/testdata).
            resources: [.copy("Fixtures"), .copy("Vectors")]
        ),
    ]
)
