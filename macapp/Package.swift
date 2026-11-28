// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Fav",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Fav", path: "Sources/Fav")
    ]
)
