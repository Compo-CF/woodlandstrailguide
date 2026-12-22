// swift-tools-version: 5.10
// Route planner tests only: `swift test` on any Mac, no simulator needed.
// The app itself is built from project.yml.
import PackageDescription

let package = Package(
    name: "TrailRouting",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "TrailRouting",
            path: "WoodlandsTrailGuide/Models",
            sources: ["Router.swift", "TrailGraph.swift", "UserDataStore.swift", "Achievement.swift"]),
        .testTarget(name: "TrailRoutingTests", dependencies: ["TrailRouting"], path: "Tests"),
    ]
)
