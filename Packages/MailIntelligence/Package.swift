// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "MailIntelligence", platforms: [.macOS(.v14)],
    products: [.library(name: "MailIntelligence", targets: ["MailIntelligence"])],
    dependencies: [.package(url: "https://github.com/ml-explore/mlx-swift-lm.git", exact: "2.29.3"),
                   .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.29.1")],
    targets: [
        .target(name: "MailIntelligence", dependencies: [
            .product(name: "MLX", package: "mlx-swift"),
            .product(name: "MLXLLM", package: "mlx-swift-lm"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm")
        ], resources: [.process("Resources")]),
        .testTarget(name: "MailIntelligenceTests", dependencies: ["MailIntelligence"], resources: [.copy("Fixtures")])
    ]
)
