// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TeapotCore",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "TeapotCore", targets: ["TeapotCore"]),
        // Local Tea Shop GraphQL server (HTTP + WebSocket) for samples and tests; not part of the app.
        .executable(name: "teapot-graphql-demo", targets: ["teapot-graphql-demo"]),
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
        .target(name: "TeapotGraphQLDemo", dependencies: ["TeapotCore"]),
        .executableTarget(name: "teapot-graphql-demo", dependencies: ["TeapotGraphQLDemo"]),
        .testTarget(
            name: "TeapotCoreTests",
            dependencies: ["TeapotCore", "TeapotGraphQLDemo"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
