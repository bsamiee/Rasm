// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "BenchmarkSupport", platforms: [.macOS(.v27)], products: [.library(name: "BenchmarkSupport", targets: ["BenchmarkSupport"])],
    dependencies: [.package(url: "https://github.com/ordo-one/benchmark", from: "1.43.4", traits: [])],
    targets: [
        .target(
            name: "BenchmarkSupport", dependencies: [.product(name: "Benchmark", package: "benchmark")], path: ".", sources: ["Measurement.swift"],
            swiftSettings: [.enableUpcomingFeature("InternalImportsByDefault"), .strictMemorySafety(), .treatAllWarnings(as: .error)])
    ])
