// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PenhasEvidence",
    platforms: [.macOS(.v12), .iOS(.v14)],
    products: [.library(name: "PenhasEvidence", targets: ["PenhasEvidence"])],
    targets: [
        .target(name: "PenhasEvidence", path: "ios/Classes/Core"),
        .testTarget(name: "PenhasEvidenceTests", dependencies: ["PenhasEvidence"], path: "native_tests/swift")
    ]
)
