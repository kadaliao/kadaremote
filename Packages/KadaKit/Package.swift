// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KadaKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "KadaCore", targets: ["KadaCore"]),
        .library(name: "KadaClientKit", targets: ["KadaClientKit"]),
        .library(name: "KadaHostKit", targets: ["KadaHostKit"]),
    ],
    targets: [
        // Optimised even in debug builds: per-byte loops are unusable at -O0.
        .target(name: "CKadaFEC", cSettings: [.unsafeFlags(["-O3"])]),
        .target(name: "CVirtualDisplay"),
        .target(name: "CPty"),
        .target(name: "KadaCore", dependencies: ["CKadaFEC"]),
        .target(name: "KadaClientKit", dependencies: ["KadaCore"]),
        .target(
            name: "KadaHostKit",
            dependencies: ["KadaCore", .target(name: "CVirtualDisplay", condition: .when(platforms: [.macOS])), .target(name: "CPty", condition: .when(platforms: [.macOS]))]
        ),
        .executableTarget(name: "kadactl", dependencies: ["KadaCore", "KadaClientKit", "KadaHostKit"]),
        .testTarget(name: "KadaCoreTests", dependencies: ["KadaCore"]),
        .testTarget(name: "KadaClientKitTests", dependencies: ["KadaClientKit"]),
        // kadactl keeps the shells that the tests open.
        .testTarget(name: "KadaHostKitTests", dependencies: ["KadaHostKit", "KadaClientKit", "kadactl"]),
    ]
)
