// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "DevelopmentHotReload",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DevelopmentHotReload", type: .dynamic, targets: ["DevelopmentHotReload"]),
    ],
    dependencies: [
        .package(url: "https://github.com/johnno1962/InjectionLite", .upToNextMajor(from: "3.0.4")),
    ],
    targets: [
        .target(name: "DevelopmentHotReloadBoot"),
        .target(
            name: "DevelopmentHotReload",
            dependencies: [
                "DevelopmentHotReloadBoot",
                .product(name: "InjectionLite", package: "InjectionLite"),
            ]
        ),
    ],
    swiftLanguageVersions: [.v5]
)
