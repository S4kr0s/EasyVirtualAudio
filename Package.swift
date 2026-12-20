// swift-tools-version: 6.0
import PackageDescription

let rtC: [CSetting] = [.unsafeFlags(["-O3", "-Wfunction-effects", "-Werror=function-effects"])]
let clt = "/Library/Developer/CommandLineTools"
let cltFw = "\(clt)/Library/Developer/Frameworks"
let easyKit = Target.Dependency.product(name: "EasyKit", package: "EasyKit")

let package = Package(
    name: "EasyVirtualAudio",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "EasyVirtualAudio", targets: ["EasyVirtualAudio"]),
        .executable(name: "eva-probe", targets: ["EVAProbe"]),
    ],
    dependencies: [.package(url: "https://github.com/S4kr0s/EasyKit.git", from: "1.0.0")],
    targets: [
        .target(name: "DAFShared", path: "Shared", sources: ["daf_vring.c", "daf_shm.c"], publicHeadersPath: "include", cSettings: rtC),
        .target(name: "DAFEngine", dependencies: ["DAFShared"], path: "Engine", publicHeadersPath: "include", cSettings: rtC, linkerSettings: [.linkedFramework("CoreAudio")]),
        .target(name: "DAFProbe", dependencies: ["DAFEngine", "DAFShared"], path: "Probe", publicHeadersPath: "include", cSettings: rtC, linkerSettings: [.linkedFramework("CoreAudio")]),
        .target(name: "DAFCore", dependencies: ["DAFEngine", "DAFShared"], path: "App/Core",
                linkerSettings: [.linkedFramework("CoreAudio"), .linkedFramework("AVFoundation"), .linkedFramework("ServiceManagement")]),
        .executableTarget(name: "EasyVirtualAudio", dependencies: ["DAFCore", easyKit, .product(name: "EasyUpdater", package: "EasyKit")], path: "App/UI"),
        .executableTarget(name: "EVAProbe", dependencies: ["DAFCore", "DAFProbe"], path: "Tools/eva-probe"),
        .testTarget(name: "DAFTests", dependencies: ["DAFCore", "DAFEngine", "DAFProbe", "DAFShared", easyKit], path: "Tests/DAFTests",
                    swiftSettings: [.unsafeFlags(["-F", cltFw, "-plugin-path", "\(clt)/usr/lib/swift/host/plugins/testing"])],
                    linkerSettings: [.unsafeFlags(["-F", cltFw, "-Xlinker", "-rpath", "-Xlinker", cltFw])]),
    ]
)
