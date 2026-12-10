// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "MailStore", platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "MailStore", targets: ["MailStore"])],
    targets: [.target(name: "MailStore"), .testTarget(name: "MailStoreTests", dependencies: ["MailStore"])])
