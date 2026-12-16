// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SoloHost",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "SoloHost", path: "Sources/SoloHost")
    ]
)
