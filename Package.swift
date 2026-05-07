// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "XooMe",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(
            name: "COpus",
            path: "Sources/COpus",
            pkgConfig: "opus",
            providers: [.brew(["opus"])]
        ),
        .executableTarget(
            name: "XooMe",
            dependencies: ["COpus"],
            path: "Sources/XooMe"
        )
    ]
)
