// swift-tools-version: 6.2
import PackageDescription

let package = Package(name: "DaymailBridge", platforms: [.macOS(.v26)],
    products: [.library(name: "DaymailBridge", targets: ["DaymailBridge"]),
               .library(name: "DaymailAlertSupport", targets: ["DaymailAlertSupport"])],
    dependencies: [.package(path: "Packages/MailStore"), .package(path: "Packages/MailTransportKit"), .package(path: "Packages/MailIntelligence")],
    targets: [.target(name: "DaymailBridge", dependencies: ["MailStore", "MailTransportKit", "MailIntelligence"]),
              .target(name: "DaymailAlertSupport"),
              .testTarget(name: "DaymailBridgeTests", dependencies: ["DaymailBridge", "MailStore", "MailTransportKit", "MailIntelligence"])])
