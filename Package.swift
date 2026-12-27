// swift-tools-version:5.9
import PackageDescription

var targets: [Target] = [
    // Real-time audio core. Plain C so nothing on the audio thread can allocate, lock or
    // touch the Swift runtime.
    .target(
        name: "CEngine",
        cSettings: [.unsafeFlags(["-O2"])],
        linkerSettings: [.linkedFramework("CoreAudio", .when(platforms: [.macOS]))]
    ),
    .target(name: "SoundcheckKit", dependencies: ["CEngine"]),
    .testTarget(name: "SoundcheckKitTests", dependencies: ["SoundcheckKit", "CEngine"]),
]
var products: [Product] = [.library(name: "SoundcheckKit", targets: ["SoundcheckKit"])]

#if os(macOS)
targets.append(.executableTarget(name: "VirtualSoundcheck", dependencies: ["SoundcheckKit"]))
products.append(.executable(name: "VirtualSoundcheck", targets: ["VirtualSoundcheck"]))
#endif

let package = Package(
    name: "VirtualSoundcheck",
    platforms: [.macOS(.v13)],
    products: products,
    targets: targets
)
