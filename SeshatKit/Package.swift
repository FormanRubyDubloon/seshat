// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Seshat",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "SeshatCore", targets: ["SeshatCore"]),
        .executable(name: "seshat-import", targets: ["seshat-import"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.9.0"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.20"),
    ],
    targets: [
        .target(
            name: "SeshatCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ],
            linkerSettings: [.linkedLibrary("xml2")]
        ),
        .executableTarget(name: "seshat-import", dependencies: ["SeshatCore"]),
        .testTarget(name: "SeshatCoreTests", dependencies: ["SeshatCore"]),
    ],
    swiftLanguageModes: [.v5]
)
