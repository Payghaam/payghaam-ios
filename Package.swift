// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Payghaam",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "Payghaam", targets: ["Payghaam"]),
    ],
    targets: [
        .target(name: "Payghaam", path: "Sources/Payghaam"),
        .testTarget(
            name: "PayghaamTests",
            dependencies: ["Payghaam"],
            path: "Tests/PayghaamTests",
            // in-app-cases.json is conformance/in-app/cases.json from the server
            // repo, copied unchanged. Edit it there, never here.
            resources: [.copy("Resources/in-app-cases.json")]
        ),
    ]
)
