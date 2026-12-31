// swift-tools-version: 6.1
import PackageDescription

// PstKit: Outlook's .pst and .ost (MS-PST) read in Swift, each message given back as MsgKit's MsgMessage.
let package = Package(
    name: "PstKit",
    platforms: [.macOS(.v14), .iOS(.v16)],
    products: [
        .library(name: "PstKit", targets: ["PstKit"]),
        .executable(name: "pstkit", targets: ["PstKitCLI"]),
    ],
    dependencies: [.package(url: "https://github.com/mtbalen/MsgKit", exact: "0.4.2")],
    targets: [
        .target(name: "PstKit", dependencies: [.product(name: "MsgKit", package: "MsgKit")]),
        .executableTarget(name: "PstKitCLI", dependencies: ["PstKit", .product(name: "MsgKit", package: "MsgKit")]),
        .testTarget(name: "PstKitTests", dependencies: ["PstKit", .product(name: "MsgKit", package: "MsgKit")]),
    ],
    swiftLanguageModes: [.v5]
)
