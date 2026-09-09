// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Honeycrisp",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "HoneycrispCore", targets: ["HoneycrispCore"]),
        .executable(name: "Honeycrisp", targets: ["Honeycrisp"])
    ],
    targets: [
        .target(name: "HoneycrispCore"),
        .executableTarget(name: "Honeycrisp", dependencies: ["HoneycrispCore"]),
        .testTarget(name: "HoneycrispCoreTests", dependencies: ["HoneycrispCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "HoneycrispAppTests", dependencies: ["Honeycrisp", "HoneycrispCore"])
    ]
)
