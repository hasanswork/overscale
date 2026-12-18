// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "rdhost",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "rdhost", path: "Sources/rdhost")]
)
