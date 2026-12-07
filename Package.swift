// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SpendBar",
    platforms: [.macOS(.v14)],
    targets: [
        // Pure logic: account config, credential chain, usage client + parser. No UI.
        .target(
            name: "SpendBarCore",
            path: "Sources/SpendBarCore"
        ),
        // Menu bar app (LSUIElement): the panel and the menu bar indicator.
        .executableTarget(
            name: "SpendBar",
            dependencies: ["SpendBarCore"],
            path: "Sources/SpendBar",
            exclude: ["Info.plist"]
        ),
        // WidgetKit extension (Notification Center). Assembled into SpendBar.app/Contents/PlugIns by scripts/bundle.sh.
        .executableTarget(
            name: "SpendBarWidget",
            dependencies: ["SpendBarCore"],
            path: "Sources/SpendBarWidget",
            swiftSettings: [.unsafeFlags(["-application-extension"])],
            // App extensions enter through Foundation's NSExtensionMain, which then hands over to the
            // @main WidgetBundle. Without this entry point the widget host's connection is dropped at once.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain", "-Xlinker", "-application_extension"])]
        ),
        // Terminal tool to exercise the credential chain and usage client headlessly.
        .executableTarget(
            name: "spendbar-cli",
            dependencies: ["SpendBarCore"],
            path: "Sources/SpendBarCLI"
        ),
        .testTarget(
            name: "SpendBarCoreTests",
            dependencies: ["SpendBarCore"],
            path: "Tests/SpendBarCoreTests",
            resources: [.copy("Fixtures")]
        ),
    ]
)
