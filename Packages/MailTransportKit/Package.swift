// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MailTransportKit",
    platforms: [.macOS(.v26)],
    products: [.library(name: "MailTransportKit", targets: ["MailTransportKit"])],
    dependencies: [
        // SwiftMail 1.18.0. Its IMAP dependency is revision-based too.
        .package(url: "https://github.com/Cocoanetics/SwiftMail.git", revision: "3b09f6e7de8273c19fb5c8f296cd2bdecc55c99e")
    ],
    targets: [
        .target(name: "MailTransportKit", dependencies: [.product(name: "SwiftMail", package: "SwiftMail")],
                resources: [.copy("Resources")]),
        .testTarget(name: "MailTransportKitTests", dependencies: ["MailTransportKit"])
    ]
)
