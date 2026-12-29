// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "TailOpsMac",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TailOpsCore", targets: ["TailOpsCore"]),
        .library(name: "TailOpsIntents", targets: ["TailOpsIntents"]),
        .library(name: "TailOpsShared", targets: ["TailOpsShared"]),
        .library(name: "TailOpsMacViews", targets: ["TailOpsMacViews"]),
        .library(name: "TailOpsWidgetViews", targets: ["TailOpsWidgetViews"])
    ],
    targets: [
        .target(name: "TailOpsCore"),
        .target(
            name: "TailOpsShared",
            dependencies: ["TailOpsCore"],
            path: "Shared",
            sources: [
                "PingSparklineView.swift",
                "PreviewFixtures.swift",
                "SharedSnapshotStore.swift",
                "TailOpsWidgetKind.swift"
            ]
        ),
        .target(
            name: "TailOpsIntents",
            dependencies: ["TailOpsCore", "TailOpsShared"],
            path: "Intents",
            sources: [
                "TailOpsWidgetIntents.swift"
            ]
        ),
        .target(
            name: "TailOpsMacViews",
            dependencies: ["TailOpsCore", "TailOpsShared"],
            path: "App",
            exclude: ["TailOpsMacApp.swift"],
            sources: [
                "AndroidAgentBridge.swift",
                "ADB.swift",
                "AndroidPhone.swift",
                "AndroidPhoneEngine.swift",
                "AndroidPhonesSettingsView.swift",
                "BoundedProcessRunner.swift",
                "HostFixStarter.swift",
                "TaildropServiceProvider.swift",
                "TailscaleStatusProvider.swift",
                "TailOpsActionSettingsModel.swift",
                "TailOpsAppUpdater.swift",
                "TailOpsCompanionReceiverService.swift",
                "TailOpsCompanionSettingsView.swift",
                "TailOpsHostDetailsWindowController.swift",
                "TailOpsPreferencesModel.swift",
                "TailOpsSettingsView.swift",
                "TailOpsSettingsWindowController.swift",
                "TailnetInterface.swift",
                "TailnetMonitor.swift"
            ]
        ),
        .target(
            name: "TailOpsWidgetViews",
            dependencies: ["TailOpsCore", "TailOpsIntents", "TailOpsShared"],
            path: "Widget",
            exclude: ["TailOpsWidgetBundle.swift"],
            sources: [
                "TailOpsWidget.swift",
                "WidgetChrome.swift"
            ]
        ),
        .testTarget(
            name: "TailOpsCoreTests",
            dependencies: ["TailOpsCore", "TailOpsShared"],
            path: "Tests/TailOpsCoreTests"
        ),
        .testTarget(
            name: "TailOpsWidgetViewsTests",
            dependencies: ["TailOpsCore", "TailOpsShared", "TailOpsWidgetViews"],
            path: "Tests/TailOpsWidgetViewsTests"
        ),
        .testTarget(
            name: "TailOpsMacViewsTests",
            dependencies: ["TailOpsCore", "TailOpsShared", "TailOpsMacViews"],
            path: "Tests/TailOpsMacViewsTests"
        )
    ]
)
