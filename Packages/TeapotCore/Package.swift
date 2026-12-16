// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TeapotCore",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "TeapotCore", targets: ["TeapotCore"]),
    ],
    targets: [
        .target(name: "TeapotCore"),
        .testTarget(
            name: "TeapotCoreTests",
            dependencies: ["TeapotCore"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
