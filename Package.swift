// swift-tools-version: 6.0
import PackageDescription

// Deliberately dependency-free: a tool that destroys data should not pull in
// third-party code that could change underneath it.
let package = Package(
    name: "Shredder",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ShredKit", targets: ["ShredKit"]),
        .executable(name: "shredder", targets: ["shredder"]),
        .executable(name: "ShredderApp", targets: ["ShredderApp"]),
    ],
    targets: [
        .target(
            name: "ShredKit",
            linkerSettings: [
                .linkedFramework("DiskArbitration"),
                .linkedFramework("IOKit"),
                .linkedFramework("Security"),
                .linkedLibrary("sqlite3"),
            ]
        ),
        .executableTarget(name: "shredder", dependencies: ["ShredKit"]),
        .executableTarget(name: "ShredderApp", dependencies: ["ShredKit"]),
        .testTarget(name: "ShredKitTests", dependencies: ["ShredKit"]),
    ]
)
