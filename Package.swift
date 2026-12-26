// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LGTMCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "LGTMCore", targets: ["LGTMCore"])],
    dependencies: [
        // Only for Linux. The app uses nothing but LGTMCore, so SwiftPM does not fetch this for it. Keep LGTMCore free of packages.
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.4.0"),
    ],
    targets: [
        .target(name: "LGTMCore", resources: [.process("Resources")]),
        .target(name: "LGTMCrypto", dependencies: [
            "LGTMCore",
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
        ]),
        // The logic of the program, so that tests can reach it.
        .target(name: "LGTMNotifier", dependencies: ["LGTMCore"]),
        .executableTarget(name: "lgtm-notifier", dependencies: ["LGTMCore", "LGTMCrypto", "LGTMNotifier"]),
        .testTarget(name: "LGTMCoreTests", dependencies: ["LGTMCore", "LGTMCrypto", "LGTMNotifier"], exclude: ["Samples"]),
    ]
)
