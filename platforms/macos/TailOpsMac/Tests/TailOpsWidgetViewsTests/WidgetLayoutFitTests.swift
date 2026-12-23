import SwiftUI
import WidgetKit
import XCTest
@testable import TailOpsCore
@testable import TailOpsShared
@testable import TailOpsWidgetViews

/// Guards against content growing past the widget's height, which WidgetKit
/// clips silently at the bottom edge. Heights are the documented macOS widget
/// sizes; ImageRenderer approximates WidgetKit layout, so keep some margin.
@MainActor
final class WidgetLayoutFitTests: XCTestCase {
    private let families: [(WidgetFamily, CGSize)] = [
        (.systemMedium, CGSize(width: 364, height: 170)),
        (.systemLarge, CGSize(width: 364, height: 382)),
        (.systemExtraLarge, CGSize(width: 780, height: 382)),
    ]

    func testBusiestTailnetFitsEveryFamilyWithAndWithoutBanner() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let hosts = (1...10).map { index in
            TailnetHost(
                id: "peer-\(index)",
                name: "workstation-\(index).example",
                role: .peer,
                status: index == 3 ? .warning : .online,
                operatingSystem: "macOS",
                primaryAddress: "100.64.0.\(index)",
                magicDNSName: "workstation-\(index).tailnet.ts.net",
                lastSeen: nil,
                services: [],
                diagnostics: TailnetHostDiagnostics(ping: TailnetPingSummary(samples: [
                    TailnetPingSample(latencyMilliseconds: 142, route: .derp),
                ])),
                connection: .derp(region: "mia"),
                keyExpiry: index == 3 ? now.addingTimeInterval(3 * 24 * 60 * 60) : nil
            )
        } + [
            // Offline too long for a tile, so it adds the "1 offline" line.
            TailnetHost(
                id: "retired", name: "retired", role: .peer, status: .offline, operatingSystem: "linux",
                primaryAddress: "100.64.0.99", magicDNSName: nil, lastSeen: nil, services: []
            ),
        ]
        let banners: [TailnetHealth?] = [
            nil,
            TailnetHealth(backendState: "Running", warnings: [String(repeating: "Long health warning ", count: 8)]),
        ]
        let refreshStates = [
            TailOpsRefreshHealth(lastAttemptAt: now, lastSuccessAt: now),
            TailOpsRefreshHealth(lastAttemptAt: now),
            TailOpsRefreshHealth(lastAttemptAt: now.addingTimeInterval(-TailOpsWidgetSchedule.refreshTimeout)),
        ]

        for health in banners {
            for refreshHealth in refreshStates {
                let entry = TailOpsEntry(
                    date: now,
                    snapshot: TailnetSnapshot(hosts: hosts, generatedAt: now, health: health),
                    actionConfiguration: TailnetActionConfiguration(),
                    refreshHealth: refreshHealth
                )
                for (family, size) in families {
                    let view = TailOpsWidgetView(entry: entry, family: family)
                        .frame(width: size.width)
                        .fixedSize(horizontal: false, vertical: true)
                    let height = try XCTUnwrap(ImageRenderer(content: view).nsImage?.size.height)

                    XCTAssertLessThanOrEqual(
                        height,
                        size.height,
                        "\(family) content is \(Int(height))pt tall (banner: \(health != nil), refresh: \(refreshHealth))"
                    )
                }
            }
        }
    }

    func testAttentionHostsWithCopyDetailsAndFixFitEveryFamily() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let hosts = (1...9).map { index in
            TailnetHost(
                id: "linux-\(index)",
                name: "fcfdev-\(index)",
                role: .peer,
                status: .warning,
                operatingSystem: "linux",
                primaryAddress: "100.64.0.\(index)",
                magicDNSName: "fcfdev-\(index).tailnet.ts.net",
                lastSeen: nil,
                services: [],
                diagnostics: TailnetHostDiagnostics(ping: TailnetPingSummary(samples: [
                    TailnetPingSample(latencyMilliseconds: 55, route: .direct),
                ])),
                connection: .direct,
                health: TailnetNodeHealth(
                    collector: "fcfdev-\(index)",
                    observedAt: now.addingTimeInterval(-120),
                    uptimeSeconds: 195_553,
                    memoryAvailableRatio: 0.25,
                    rootDiskUsedRatio: 0.45,
                    failedUnits: ["openclaw-gateway.service"],
                    temperatureCelsius: 37.4,
                    warnings: ["1 failed systemd unit"]
                )
            )
        }
        let entry = TailOpsEntry(
            date: now,
            snapshot: TailnetSnapshot(
                hosts: hosts,
                generatedAt: now,
                health: TailnetHealth(backendState: "Running", warnings: ["DNS warning"]),
                offersFix: true
            ),
            actionConfiguration: TailnetActionConfiguration(),
            refreshHealth: TailOpsRefreshHealth(lastAttemptAt: now, lastSuccessAt: now)
        )

        for (family, size) in families {
            let view = TailOpsWidgetView(entry: entry, family: family)
                .frame(width: size.width)
                .fixedSize(horizontal: false, vertical: true)
            let height = try XCTUnwrap(ImageRenderer(content: view).nsImage?.size.height)

            XCTAssertLessThanOrEqual(
                height,
                size.height,
                "\(family) attention layout is \(Int(height))pt tall (limit: \(Int(size.height))pt)"
            )
        }
    }
}
