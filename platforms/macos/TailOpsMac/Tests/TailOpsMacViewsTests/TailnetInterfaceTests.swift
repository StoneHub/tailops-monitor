import Foundation
import Network
import XCTest
@testable import TailOpsMacViews

final class TailnetInterfaceTests: XCTestCase {
    func testOnlyTailnetAddressesMayConnect() {
        XCTAssertTrue(isTailnet("100.64.0.1"))
        XCTAssertTrue(isTailnet("100.127.255.254"))
        XCTAssertTrue(isTailnet("fd7a:115c:a1e0::1"))
        XCTAssertTrue(isTailnet("::ffff:100.100.1.1"))

        XCTAssertFalse(isTailnet("100.63.255.255"))
        XCTAssertFalse(isTailnet("100.128.0.1"))
        XCTAssertFalse(isTailnet("192.168.1.20"))
        XCTAssertFalse(isTailnet("127.0.0.1"))
        XCTAssertFalse(isTailnet("fe80::1"))
        XCTAssertFalse(isTailnet("::ffff:192.168.1.20"))
    }

    func testListenerBindsOnlyToThisMacsTailnetAddresses() {
        let candidates = [
            "127.0.0.1", "192.168.1.20", "10.0.0.5", "fe80::1", "::1",
            "fd7a:115c:a1e0::2a", "100.101.102.103", "100.101.102.103"
        ].map { NWEndpoint.Host($0) }

        let hosts = TailnetInterface.bindHosts(from: candidates)

        XCTAssertEqual(hosts.count, 2)
        XCTAssertEqual(Set(hosts), Set([NWEndpoint.Host("100.101.102.103"), NWEndpoint.Host("fd7a:115c:a1e0::2a")]))
    }

    func testListenerHasNothingToBindWithoutATailnetAddress() {
        let wifiOnly = ["192.168.1.20", "fe80::1", "127.0.0.1"].map { NWEndpoint.Host($0) }

        XCTAssertTrue(TailnetInterface.bindHosts(from: wifiOnly).isEmpty)
    }

    func testBindHostsAreStableAcrossRescans() {
        let first = ["fd7a:115c:a1e0::2a", "100.101.102.103"].map { NWEndpoint.Host($0) }
        let second = ["100.101.102.103", "fd7a:115c:a1e0::2a"].map { NWEndpoint.Host($0) }

        XCTAssertEqual(
            TailnetInterface.bindHosts(from: first),
            TailnetInterface.bindHosts(from: second)
        )
    }

    func testInterfaceScanOnlyReportsUsableAddresses() {
        let tailnetHosts = TailnetInterface.bindHosts(
            from: TailnetInterface.interfaceAddresses()
        )
        XCTAssertTrue(tailnetHosts.allSatisfy {
            TailnetInterface.isTailnetAddress(.hostPort(host: $0, port: 39118))
        })
    }

    private func isTailnet(_ address: String) -> Bool {
        TailnetInterface.isTailnetAddress(.hostPort(host: NWEndpoint.Host(address), port: 39118))
    }
}
