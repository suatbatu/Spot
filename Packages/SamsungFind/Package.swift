// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SamsungFind", platforms: [.iOS("18.1"), .macOS("14.0")],
    products: [.library(name: "SamsungFind", targets: ["SamsungFind"])],
    targets: [
        .target(name: "SamsungFind"),
        .testTarget(name: "SamsungFindTests", dependencies: ["SamsungFind"]),
    ]
)
