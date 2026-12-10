// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DirectiveKit",
    platforms: [
        .iOS(.v18),
        .macOS(.v14)
    ],
    products: [
        .library(name: "DirectiveKit", targets: ["DirectiveKit"])
    ],
    targets: [
        .target(
            name: "DirectiveKit",
            path: "Sources/DirectiveKit",
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ]
        ),
        .testTarget(
            name: "DirectiveKitTests",
            dependencies: ["DirectiveKit"],
            path: "Tests/DirectiveKitTests"
        )
    ],
    swiftLanguageModes: [.v6]
)
