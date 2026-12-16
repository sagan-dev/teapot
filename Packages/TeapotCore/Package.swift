// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TeapotCore",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "TeapotCore", targets: ["TeapotCore"]),
    ],
    dependencies: [
        // YAML for OpenAPI specs (MIT). Only used to read .yaml/.yml specs.
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.0.0"),
    ],
    targets: [
        .target(
            name: "TeapotCore",
            dependencies: [.product(name: "Yams", package: "Yams")],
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
