// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TeapotCore",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "TeapotCore", targets: ["TeapotCore"]),
    ],
    targets: [
        .target(
            name: "TeapotCore",
            swiftSettings: [
                // JavaScriptCore's private execution-time watchdog for scripts: Debug only.
                // Release (App Store) builds use the public-API thread deadline instead.
                .define("TEAPOT_SCRIPT_WATCHDOG", .when(configuration: .debug)),
            ]
        ),
        .testTarget(
            name: "TeapotCoreTests",
            dependencies: ["TeapotCore"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
