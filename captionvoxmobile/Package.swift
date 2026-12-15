// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "FielvioPhone",
    platforms: [.iOS("27.0"), .macOS(.v14)],
    products: [.library(name: "FielvioPhoneCore", targets: ["FielvioPhoneCore"])],
    targets: [
        .target(name: "FielvioPhoneCore", path: "Sources/Core")
    ], swiftLanguageModes: [.v5])
