import TailOpsCore
import XCTest
@testable import TailOpsMacViews

/// Which records belong to one phone. A wrong match would connect, or star, someone else's.
final class AndroidPhoneTests: XCTestCase {
    private let fold = KnownAndroidPhone(
        id: "TESTSERIAL1",
        displayName: "Test Fold",
        model: "Pixel Fold",
        hardwareSerial: "TESTSERIAL1",
        mdnsServiceName: "adb-TESTSERIAL1-aBcDeF",
        tailnetIP: "100.64.0.7",
        tailnetName: "Test Fold",
        lastEndpoint: "192.0.2.46:42673",
        autoConnect: true
    )
    private let foldIdentity = AndroidPhone.Identity(displayName: "Test Fold", model: "Pixel Fold", hardwareSerial: "TESTSERIAL1")
    private let foldPeer = TailnetPhone(name: "Test Fold", address: "100.64.0.7")
    private let foldService = AndroidPhoneTests.service("adb-TESTSERIAL1-aBcDeF", "192.0.2.46:42673")

    private static func service(_ name: String, _ endpoint: String) -> ADB.Service {
        ADB.Service(name: name, type: ADB.connectServiceType, endpoint: endpoint, host: ADB.host(ofEndpoint: endpoint)!)
    }

    private func list(
        _ devices: String = "",
        services: [ADB.Service] = [],
        peers: [TailnetPhone] = [],
        known: [KnownAndroidPhone] = [],
        verified: [String: AndroidPhone.Identity] = [:]
    ) -> [AndroidPhone] {
        AndroidPhone.reconcile(
            rows: ADB.deviceRows(devices), services: services, tailnetPeers: peers,
            known: known, verified: verified, busy: [:], errors: [:]
        )
    }

    func testOnePhoneSeenThreeWaysIsOneRowAndEmulatorsAreLeftOut() {
        let phones = list(
            """
            adb-TESTSERIAL1-aBcDeF._adb-tls-connect._tcp device model:SM_F976U transport_id:1
            emulator-5554 device model:sdk_gphone64_arm64 transport_id:2
            """,
            services: [foldService, Self.service("adb-TESTSERIAL2-gHiJkL", "192.0.2.182:43627")],
            peers: [foldPeer, TailnetPhone(name: "Pixel 6a", address: "100.64.0.43")],
            known: [fold],
            verified: ["adb-TESTSERIAL1-aBcDeF._adb-tls-connect._tcp": foldIdentity]
        )
        XCTAssertEqual(phones.map(\.displayName), ["Test Fold", "Pixel 6a", "adb-TESTSERIAL2-gHiJkL"])
        XCTAssertTrue(phones[0].isConnected)
        XCTAssertEqual(phones[0].endpoint, "192.0.2.46:42673")
        XCTAssertEqual(phones[0].tailnetIP, "100.64.0.7")
        XCTAssertEqual(phones[1].transport, .tailscale)
        XCTAssertFalse(phones[2].isKnown)
        XCTAssertEqual(phones[0].detail, "Pixel Fold · Wi-Fi · 192.0.2.46:42673")
    }

    func testAnotherPhoneAtAStarredPhonesAddressGetsNeitherItsNameNorItsStar() {
        let phones = list(services: [Self.service("adb-OTHER999-zzz", "192.0.2.46:42673")], known: [fold])
        XCTAssertEqual(phones.count, 1)
        XCTAssertNotEqual(phones[0].id, fold.id)
        XCTAssertFalse(phones[0].autoConnect)
        XCTAssertFalse(phones[0].isKnown)
    }

    func testTailscalePhonesWithTheSameNameStaySeparate() {
        let starred = KnownAndroidPhone(id: "tailnet:100.64.0.21", displayName: "Pixel 6a", tailnetIP: "100.64.0.21", autoConnect: true)
        let phones = list(
            peers: [TailnetPhone(name: "Pixel 6a", address: "100.64.0.21"), TailnetPhone(name: "Pixel 6a", address: "100.64.0.22")],
            known: [starred]
        )
        XCTAssertEqual(phones.filter(\.autoConnect).map(\.tailnetIP), ["100.64.0.21"])
        XCTAssertEqual(phones.count, 2)
    }

    func testSavedTailscaleAddressIsUnusedWhileThePhoneIsOffTheTailnet() {
        let phones = list(services: [foldService], known: [fold])
        XCTAssertEqual(phones.count, 1)
        XCTAssertNil(phones[0].tailnetIP)
    }

    func testPhoneOnUSBKeepsItsWirelessRow() throws {
        let phones = list(
            "TESTSERIAL1 device usb:1-1 model:SM_F976U transport_id:1",
            services: [foldService], known: [fold], verified: ["TESTSERIAL1": foldIdentity]
        )
        XCTAssertEqual(phones.count, 2)
        let usb = try XCTUnwrap(phones.first { $0.transport == .usb })
        let wifi = try XCTUnwrap(phones.first { $0.transport == .wifi })
        XCTAssertTrue(usb.isConnected && !usb.canDisconnect && !usb.canStar)
        XCTAssertTrue(!wifi.isConnected && wifi.canStar && wifi.autoConnect)
    }

    func testOfflineRowCanBeConnectedAgainOnceThePhoneIsSeen() {
        let moved = list(
            "adb-TESTSERIAL1-aBcDeF._adb-tls-connect._tcp offline transport_id:4",
            services: [Self.service("adb-TESTSERIAL1-aBcDeF", "192.0.2.46:49999")], known: [fold]
        )
        XCTAssertEqual(moved.map(\.state), [.available])
        XCTAssertEqual(moved[0].endpoint, "192.0.2.46:49999")

        let tailscale = list("100.64.0.7:41234 offline transport_id:5", peers: [foldPeer], known: [fold])
        XCTAssertEqual(tailscale.map(\.state), [.available])
        XCTAssertEqual(tailscale[0].transport, .tailscale)
    }

    func testConnectedTailscaleRowKeepsItsAddressWhenThePhoneIsAlsoOnWiFi() {
        let phones = list(
            "100.64.0.7:41234 device transport_id:6",
            services: [foldService], peers: [foldPeer], known: [fold], verified: ["100.64.0.7:41234": foldIdentity]
        )
        XCTAssertEqual(phones.count, 1)
        XCTAssertEqual(phones[0].transport, .tailscale)
        XCTAssertEqual(phones[0].endpoint, "100.64.0.7:41234")
    }

    func testBareAddressCannotBeStarred() {
        XCTAssertEqual(list("192.0.2.99:44444 offline transport_id:9").map(\.canStar), [false])
    }

    func testJoiningTwoRecordsOfOnePhoneKeepsItsStar() {
        let usb = KnownAndroidPhone(id: "TESTSERIAL1", displayName: "Test Fold", hardwareSerial: "TESTSERIAL1")
        let tailnet = KnownAndroidPhone(id: "tailnet:100.64.0.7", displayName: "Test Fold", tailnetIP: "100.64.0.7", autoConnect: true)
        let seen = KnownAndroidPhone(
            id: "TESTSERIAL1", displayName: "Test Fold", hardwareSerial: "TESTSERIAL1",
            tailnetIP: "100.64.0.7", lastEndpoint: "100.64.0.7:41234", lastConnectedAt: Date()
        )
        let saved = AndroidPhone.merging(seen, star: nil, into: [usb, tailnet])
        XCTAssertEqual(saved.map(\.id), ["TESTSERIAL1"])
        XCTAssertTrue(saved[0].autoConnect)
        XCTAssertEqual(saved[0].tailnetIP, "100.64.0.7")
        XCTAssertFalse(AndroidPhone.merging(seen, star: false, into: saved)[0].autoConnect)
    }

    func testPairedPhoneIsRecognizedByItsGuidOrItsAddress() {
        XCTAssertTrue(AndroidPhone.matchesPairedDevice("adb-R5CX123-abc._adb-tls-connect._tcp", host: "192.0.2.9", guid: "adb-R5CX123"))
        XCTAssertTrue(AndroidPhone.matchesPairedDevice("[fe80::1]:38222", host: "fe80::1", guid: nil))
        XCTAssertFalse(AndroidPhone.matchesPairedDevice("192.0.2.8:38222", host: "192.0.2.9", guid: nil))
    }

    func testPortScanFindsAListener() async throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = Darwin.bind(listener, $0, length)
                _ = listen(listener, 8)
                _ = getsockname(listener, $0, &length)
            }
        }
        let port = UInt16(bigEndian: address.sin_port)
        let found = await ADB.openPorts(host: "127.0.0.1", ports: (port - 100)...(port < 65_435 ? port + 100 : port))
        XCTAssertTrue(found.contains(port))
    }

    // MARK: The TailOps phone app

    func testPhoneAppPackagesMatchExactly() {
        XCTAssertEqual(TailOpsPhoneApp.installed(in: "package:dev.tailops.companion.dev\r\npackage:dev.tailops.companion\n"),
                       ["dev.tailops.companion", "dev.tailops.companion.dev"])
        XCTAssertEqual(TailOpsPhoneApp.installed(in: "package:dev.tailops.companion.debug\n"), [])
    }

    func testPhoneAppPermission() {
        XCTAssertEqual(TailOpsPhoneApp.isAllowed(in: "  android.permission.WRITE_SECURE_SETTINGS: granted=true\n"), true)
        XCTAssertEqual(TailOpsPhoneApp.isAllowed(in: "  android.permission.WRITE_SECURE_SETTINGS: granted=false\n"), false)
        XCTAssertNil(TailOpsPhoneApp.isAllowed(in: "  android.permission.INTERNET: granted=true\n"), "Too old to ask for it")
    }
}
