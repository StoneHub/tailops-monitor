import Foundation
import XCTest
@testable import TailOpsCore
@testable import TailOpsMacViews
@testable import TailOpsShared

@MainActor
final class TailOpsHostDetailsModelTests: XCTestCase {
    func testLoadsSelectedHostAndUpdatesOnSnapshotNotification() async throws {
        let observedAt = Date(timeIntervalSince1970: 1_797_868_800)
        let initialHost = TailnetHost(
            id: "peer-fcfdev",
            name: "fcfdev",
            role: .peer,
            status: .warning,
            operatingSystem: "linux",
            primaryAddress: "100.64.0.12",
            magicDNSName: "fcfdev.tailnet.ts.net",
            lastSeen: nil,
            services: [],
            health: TailnetNodeHealth(
                collector: "fcfdev",
                observedAt: observedAt,
                failedUnits: ["openclaw-gateway.service"],
                warnings: ["1 failed systemd unit"]
            )
        )
        let store = InMemoryTailOpsStore(snapshot: TailnetSnapshot(hosts: [initialHost], generatedAt: observedAt))
        let model = TailOpsHostDetailsModel(hostID: "peer-fcfdev", tailnetStore: store)

        XCTAssertEqual(model.host?.name, "fcfdev")
        XCTAssertEqual(model.sshTarget, "fcfdev.tailnet.ts.net")
        XCTAssertTrue(model.diagnosticDetailsText.contains("openclaw-gateway.service"))

        let healedHost = TailnetHost(
            id: "peer-fcfdev",
            name: "fcfdev",
            role: .peer,
            status: .online,
            operatingSystem: "linux",
            primaryAddress: "100.64.0.12",
            magicDNSName: "fcfdev.tailnet.ts.net",
            lastSeen: nil,
            services: [],
            health: TailnetNodeHealth(
                collector: "fcfdev",
                observedAt: observedAt.addingTimeInterval(600),
                failedUnits: [],
                warnings: []
            )
        )
        let updatedSnapshot = TailnetSnapshot(hosts: [healedHost], generatedAt: observedAt.addingTimeInterval(600))
        try store.save(updatedSnapshot)
        NotificationCenter.default.post(name: .tailOpsSnapshotDidUpdate, object: updatedSnapshot)

        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.host?.status, .online)
        XCTAssertEqual(model.host?.health?.failedUnits, [])
    }

    func testRefreshInvokesHandlerAndReloadsStore() async throws {
        let store = InMemoryTailOpsStore(snapshot: TailnetSnapshot(hosts: []))
        var refreshCalls = 0
        let model = TailOpsHostDetailsModel(
            hostID: "fcfdev",
            tailnetStore: store,
            refreshHandler: {
                refreshCalls += 1
                try? store.save(TailnetSnapshot(hosts: [
                    TailnetHost(
                        id: "peer-fcfdev",
                        name: "fcfdev",
                        role: .peer,
                        status: .warning,
                        operatingSystem: "linux",
                        primaryAddress: "100.64.0.12",
                        magicDNSName: "fcfdev.tailnet.ts.net",
                        lastSeen: nil,
                        services: []
                    )
                ]))
            }
        )

        XCTAssertNil(model.host)
        model.refresh()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(model.host?.name, "fcfdev")
        XCTAssertFalse(model.isRefreshing)
    }
}
