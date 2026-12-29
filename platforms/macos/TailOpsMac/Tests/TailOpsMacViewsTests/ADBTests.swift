import Foundation
import XCTest
@testable import TailOpsMacViews

final class ADBTests: XCTestCase {
    func testDeviceRowsKeepDevicesThatAreNotReady() {
        let rows = ADB.deviceRows("""
        * daemon started successfully
        List of devices attached
        adb-TESTSERIAL2-gHiJkL._adb-tls-connect._tcp device product:b7suew model:SM_F766U1 device:b7s transport_id:2
        other unauthorized
        stale offline
        usb12345 device usb:1-1 model:Pixel_6a transport_id:3
        """)

        XCTAssertEqual(rows.map(\.state), ["device", "unauthorized", "offline", "device"])
        XCTAssertEqual(rows[0].model, "SM F766U1")
        XCTAssertEqual(rows[0].transportID, "2")
        XCTAssertFalse(rows[0].isUSB)
        XCTAssertTrue(rows[3].isUSB)
        XCTAssertEqual(rows[3].model, "Pixel 6a")
    }

    func testServicesKeepPairingAndDebuggingPortsApart() {
        let services = ADB.services("""
        List of discovered mdns services
        studio-selected _adb-tls-pairing._tcp. 192.168.1.2:37111
        adb-phone _adb-tls-connect._tcp 192.168.1.2:38222
        other _adb._tcp 192.168.1.3:5555
        """)

        XCTAssertEqual(services.map(\.type), [ADB.pairingServiceType, ADB.connectServiceType])
        XCTAssertEqual(services.map(\.endpoint), ["192.168.1.2:37111", "192.168.1.2:38222"])
        XCTAssertEqual(services[0].host, services[1].host)
    }

    func testSerialsNameTheirTransportAndPhone() {
        XCTAssertEqual(ADB.transport(of: "R5CX123ABC"), "usb")
        XCTAssertEqual(ADB.transport(of: "emulator-5554"), "emulator")
        XCTAssertEqual(ADB.transport(of: "192.168.1.2:38222"), "wifi")
        XCTAssertEqual(ADB.serviceName(ofSerial: "adb-TESTSERIAL2-gHiJkL._adb-tls-connect._tcp"), "adb-TESTSERIAL2-gHiJkL")
        XCTAssertEqual(ADB.hardwareSerial(ofService: "adb-TESTSERIAL2-gHiJkL"), "TESTSERIAL2")
        XCTAssertEqual(ADB.hardwareSerial(ofService: "adb-TESTSERIAL2-gHiJkL._adb-tls-connect._tcp"), "TESTSERIAL2")
        XCTAssertNil(ADB.hardwareSerial(ofService: "studio-abc"))
        XCTAssertNil(ADB.hardwareSerial(ofService: "adb-unknown-gHiJkL"), "Every phone that hides its serial says this")
        XCTAssertEqual(ADB.host(ofEndpoint: "[fe80::1]:38222"), "[fe80::1]")
    }

    func testTheChosenADBIsUsedFirst() throws {
        let adb = try FakeADB()
        defer { adb.remove() }

        XCTAssertEqual(ADB.resolve(defaults: adb.defaults), adb.url.path)
        XCTAssertEqual(ADB.resolve(explicit: "/bin/echo", defaults: adb.defaults), "/bin/echo")
    }
}
