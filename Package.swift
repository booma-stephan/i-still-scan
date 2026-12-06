// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "ScanDesk",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ScanDesk", targets: ["ScanDesk"]),
        .executable(name: "scandesk-mcp", targets: ["ScanDeskMCP"])
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.0")
    ],
    targets: [
        .target(name: "ScanDeskBridge"),
        .executableTarget(name: "ScanDesk", dependencies: ["ScanDeskBridge"]),
        .executableTarget(name: "ScanDeskMCP", dependencies: [
            "ScanDeskBridge",
            .product(name: "MCP", package: "swift-sdk")
        ]),
        .testTarget(name: "ScanDeskTests", dependencies: ["ScanDesk", "ScanDeskBridge"])
    ],
    swiftLanguageModes: [.v5]
)
