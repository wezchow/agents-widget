// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AgentsWidget",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "AgentsWidget",
            path: "AgentsWidget/App"
        )
    ]
)
