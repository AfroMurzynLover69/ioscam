// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "IOSCAM",
    platforms: [
        .iOS(.v17),
    ],
    products: [
        .library(
            name: "IOSCAM",
            targets: ["IOSCAM"]
        ),
    ],
    targets: [
        .target(
            name: "IOSCAM",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
