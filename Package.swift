// swift-tools-version: 6.0
// The app, the probe CLI and the tests. The HAL driver is built by the Makefile
// (SwiftPM cannot produce a CFPlugIn .driver bundle).
import PackageDescription

let realtimeCFlags: [CSetting] = [
    .unsafeFlags(["-O3", "-Wfunction-effects", "-Werror=function-effects"]),
]

// With only the Command Line Tools installed, SwiftPM looks for Swift Testing in the wrong
// place; point it at the real locations (harmless when they don't exist, e.g. with Xcode).
let cltDeveloper = "/Library/Developer/CommandLineTools"
let cltTestingFrameworks = "\(cltDeveloper)/Library/Developer/Frameworks"
let cltTestingSwiftFlags: [SwiftSetting] = [
    .unsafeFlags([
        "-F", cltTestingFrameworks,
        "-plugin-path", "\(cltDeveloper)/usr/lib/swift/host/plugins/testing",
    ]),
]
let cltTestingLinkerFlags: [LinkerSetting] = [
    .unsafeFlags(["-F", cltTestingFrameworks, "-Xlinker", "-rpath", "-Xlinker", cltTestingFrameworks]),
]

let package = Package(
    name: "EasyVirtualAudio",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "EasyVirtualAudio", targets: ["EasyVirtualAudio"]),
        .executable(name: "eva-probe", targets: ["EVAProbe"]),
    ],
    dependencies: [
        .package(url: "https://github.com/S4kr0s/EasyKit.git", from: "1.0.0"),
    ],
    targets: [
        .target(
            name: "DAFShared",
            path: "Shared",
            sources: ["daf_vring.c", "daf_shm.c"],
            publicHeadersPath: "include",
            cSettings: realtimeCFlags
        ),
        .target(
            name: "DAFEngine",
            dependencies: ["DAFShared"],
            path: "Engine",
            publicHeadersPath: "include",
            cSettings: realtimeCFlags,
            linkerSettings: [.linkedFramework("CoreAudio")]
        ),
        .target(
            name: "DAFProbe",
            dependencies: ["DAFEngine", "DAFShared"],
            path: "Probe",
            publicHeadersPath: "include",
            cSettings: realtimeCFlags,
            linkerSettings: [.linkedFramework("CoreAudio")]
        ),
        .target(
            name: "DAFCore",
            dependencies: ["DAFEngine", "DAFShared"],
            path: "App/Core",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .executableTarget(
            name: "EasyVirtualAudio",
            dependencies: [
                "DAFCore",
                .product(name: "EasyKit", package: "EasyKit"),
                .product(name: "EasyUpdater", package: "EasyKit"),
            ],
            path: "App/UI"
        ),
        .executableTarget(
            name: "EVAProbe",
            dependencies: ["DAFCore", "DAFProbe"],
            path: "Tools/eva-probe"
        ),
        .testTarget(
            name: "DAFTests",
            dependencies: ["DAFCore", "DAFEngine", "DAFProbe", "DAFShared", .product(name: "EasyKit", package: "EasyKit")],
            path: "Tests/DAFTests",
            swiftSettings: cltTestingSwiftFlags,
            linkerSettings: cltTestingLinkerFlags
        ),
    ]
)
