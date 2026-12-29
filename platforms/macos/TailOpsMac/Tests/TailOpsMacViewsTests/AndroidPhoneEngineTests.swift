import AppKit
import SwiftUI
import TailOpsCore
import TailOpsShared
import XCTest
@testable import TailOpsMacViews

/// The Phones page against a scripted adb. Nothing here reaches a phone, the network, or the
/// Mac's own ADB server.
@MainActor
final class AndroidPhoneEngineTests: XCTestCase {
    private var fake: FakeADB!
    private var engines: [AndroidPhoneEngine] = []

    override func setUp() async throws {
        fake = try FakeADB()
    }

    override func tearDown() async throws {
        engines.forEach { $0.close() }
        engines = []
        fake.remove()
    }

    private func makeEngine(tailnet: [TailnetPhone] = []) -> AndroidPhoneEngine {
        let engine = AndroidPhoneEngine(defaults: fake.defaults, ownPhones: { tailnet })
        engine.polls = false
        engine.searchesNetwork = false
        engine.starredPassWindow = 0.6
        engine.starredPassInterval = 0
        engines.append(engine)
        return engine
    }

    private func wait(
        _ what: String, seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line,
        until isDone: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !isDone(), Date() < deadline { try await Task.sleep(for: .milliseconds(15)) }
        guard !isDone() else { return }
        XCTFail("Still waiting for \(what). adb was asked: \(fake.calls)", file: file, line: line)
        throw CancellationError()
    }

    private func refresh(_ engine: AndroidPhoneEngine) async throws {
        let before = engine.refreshCount
        engine.refresh()
        try await wait("a refresh") { engine.refreshCount > before && !engine.isRefreshing }
    }

    /// `case` branches for a phone that answers on `address`, given as `-s serial` or `-t id`.
    private func phone(_ address: String, serial: String, model: String, name: String = "null") -> String {
        """
        '\(address) get-state') echo device;;
        '\(address) shell getprop ro.product.model') echo '\(model)';;
        '\(address) shell settings get global device_name') echo '\(name)';;
        '\(address) shell getprop ro.serialno') echo '\(serial)';;

        """
    }

    /// An adb with two advertised phones. The files `attached` and `advertised` are its state.
    private func scriptTwoPhones() throws {
        try fake.write("", to: "attached")
        try fake.write("""
        adb-PIXEL111-abc _adb-tls-connect._tcp 192.0.2.55:41200
        adb-FOLD222-xyz _adb-tls-connect._tcp 192.0.2.42:38222

        """, to: "advertised")
        let attached = fake.path("attached").path
        try fake.answer("""
        'devices -l') echo 'List of devices attached'; cat '\(attached)';;
        'kill-server'|'start-server') ;;
        'mdns services') cat '\(fake.path("advertised").path)';;
        'connect '*) echo "$2 device" >> '\(attached)'; echo "connected to $2";;
        'disconnect '*) grep -v "$2" '\(attached)' > '\(attached).new'; mv '\(attached).new' '\(attached)';;
        """ + "\n"
            + phone("-s 192.0.2.42:38222", serial: "FOLD222", model: "Pixel Fold", name: "Test Fold")
            + phone("-s 192.0.2.55:41200", serial: "PIXEL111", model: "Pixel 9", name: "Test Pixel"))
    }

    // MARK: Opening the page

    func testExistingConnectionIsKeptAndNamed() async throws {
        try fake.answer("""
        'devices -l') echo '192.0.2.42:38222 device model:SM_F976U';;
        'mdns services') ;;
        """ + "\n" + phone("-s 192.0.2.42:38222", serial: "FOLD222", model: "Pixel Fold", name: "Test Fold"))
        let engine = makeEngine()
        engine.open()
        try await wait("the phone") { engine.connectedPhones.count == 1 }
        XCTAssertEqual(engine.phones[0].displayName, "Test Fold")
        XCTAssertEqual(engine.phones[0].model, "Pixel Fold")
        XCTAssertFalse(fake.calls.contains("kill-server"))
    }

    func testPhoneThatAppearsOnTheSecondLookStopsTheServerRestart() async throws {
        try fake.answer("""
        'devices -l') if test -f '\(fake.path("looked").path)'; then echo 'USB123 device usb:1-1'; else touch '\(fake.path("looked").path)'; fi;;
        'mdns services') ;;
        """ + "\n" + phone("-s USB123", serial: "USB123", model: "Pixel 6a"))
        let engine = makeEngine()
        engine.open()
        try await wait("the phone") { engine.connectedPhones.count == 1 }
        XCTAssertFalse(fake.calls.contains("kill-server"))
    }

    func testUnusablePhonesAreKeptAndExplained() async throws {
        try fake.answer("""
        'devices -l') printf 'R5CX123ABC unauthorized\\nstale:5555 offline\\n';;
        'mdns services') ;;
        """)
        let engine = makeEngine()
        engine.open()
        try await wait("the first look") { engine.refreshCount == 1 }
        XCTAssertEqual(Set(engine.phones.map(\.state)), [.unauthorized, .offline])
        XCTAssertTrue(engine.log.contains("R5CX123ABC is listed but not usable: this Mac is not authorized"))
        XCTAssertTrue(engine.log.contains("stale:5555 is listed but not usable: the phone is not responding"))
        XCTAssertFalse(fake.calls.contains("kill-server"))
    }

    func testFailedInventoryNeverRestartsTheServer() async throws {
        try fake.script("exit 1")
        let engine = makeEngine()
        engine.open()
        try await wait("the problem") { engine.problem != nil }
        XCTAssertFalse(fake.calls.contains("kill-server"))
    }

    func testClosingThePageStopsAHangingCommandButNotTheServer() async throws {
        let pidFile = fake.path("pid")
        try fake.script("echo $$ > '\(pidFile.path)'; exec /bin/sleep 30")
        let engine = makeEngine()
        engine.open()
        var pid: Int32?
        try await wait("the command") {
            pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return pid != nil
        }
        engine.close()
        try await wait("the command to stop") { kill(pid!, 0) != 0 }
        XCTAssertTrue(engine.isIdle)
        XCTAssertFalse(fake.calls.contains("kill-server"))
    }

    func testServerIsRestartedOnceWhenNothingIsAttached() async throws {
        try scriptTwoPhones()
        let engine = makeEngine()
        engine.open()
        try await wait("both phones") { engine.availablePhones.count == 2 && engine.refreshCount == 1 }
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("connect") }, "A phone nobody starred must not connect")
        engine.close()
        engine.open()
        try await wait("both phones again") { engine.availablePhones.count == 2 && engine.refreshCount == 1 }
        XCTAssertEqual(fake.calls.filter { $0 == "kill-server" }.count, 1)
        XCTAssertTrue(fake.autoConnectSettings.contains("start-server:0"))
    }

    // MARK: Connecting and disconnecting

    func testPhonesConnectAndDisconnectOneByOne() async throws {
        try scriptTwoPhones()
        let engine = makeEngine()
        engine.open()
        try await wait("both phones") { engine.availablePhones.count == 2 }
        for id in engine.phones.map(\.id) { engine.connect(id) }
        try await wait("both connections") { engine.connectedPhones.count == 2 }
        engine.disconnect("PIXEL111")
        try await wait("the disconnect") { engine.connectedPhones.count == 1 && engine.availablePhones.count == 1 }
        XCTAssertEqual(engine.connectedPhones[0].displayName, "Test Fold")
        XCTAssertEqual(engine.availablePhones[0].displayName, "Test Pixel", "Its name is remembered")
        XCTAssertTrue(fake.calls.contains("disconnect 192.0.2.55:41200"))
        XCTAssertFalse(fake.calls.contains("disconnect 192.0.2.42:38222"))
    }

    func testDisconnectEndsBothWirelessConnectionsAndKeepsUSB() async throws {
        try fake.write("""
        adb-FOLD222-xyz._adb-tls-connect._tcp device
        192.0.2.42:38222 device
        FOLD222 device usb:1-1

        """, to: "attached")
        let attached = fake.path("attached").path
        try fake.answer("""
        'devices -l') cat '\(attached)';;
        'mdns services') echo 'adb-FOLD222-xyz _adb-tls-connect._tcp 192.0.2.42:38222';;
        'disconnect '*) grep -v "^$2" '\(attached)' > '\(attached).new'; mv '\(attached).new' '\(attached)';;
        '-s '*' get-state') echo device;;
        '-s '*' ro.product.model') echo Pixel Fold;;
        '-s '*' device_name') echo 'Test Fold';;
        '-s '*' ro.serialno') echo FOLD222;;
        """)
        let engine = makeEngine()
        engine.open()
        try await wait("both rows") { engine.connectedPhones.count == 2 }
        let wifi = try XCTUnwrap(engine.connectedPhones.first { $0.transport == .wifi })
        XCTAssertEqual(wifi.wirelessSerials.count, 2)
        engine.disconnect(wifi.id)
        try await wait("the disconnect") { engine.connectedPhones.count == 1 && engine.availablePhones.count == 1 }
        XCTAssertEqual(engine.connectedPhones[0].transport, .usb)
    }

    func testNothingIsDisconnectedWithoutAFreshList() async throws {
        try fake.write("", to: "listing")
        try fake.answer("""
        'devices -l') test -e '\(fake.path("listing").path)' || exit 1; echo '192.0.2.88:40000 device transport_id:10';;
        'mdns services'|disconnect*) ;;
        """ + "\n" + phone("-t 10", serial: "SER1", model: "PhoneOne"))
        let engine = makeEngine()
        engine.open()
        try await wait("the phone") { engine.connectedPhones.count == 1 && !engine.isRefreshing }
        try FileManager.default.removeItem(at: fake.path("listing"))
        engine.disconnect(engine.connectedPhones[0].id)
        try await wait("the failure") { engine.phones.first?.errorMessage != nil }
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("disconnect") })
    }

    func testPhoneThatLeftAlreadyIsNotDisconnectedByAddress() async throws {
        try fake.write("192.0.2.88:40000 device transport_id:10\n", to: "attached")
        try fake.answer("""
        'devices -l') cat '\(fake.path("attached").path)';;
        'mdns services'|disconnect*) ;;
        """ + "\n" + phone("-t 10", serial: "SER1", model: "PhoneOne"))
        let engine = makeEngine()
        engine.open()
        try await wait("the phone") { engine.connectedPhones.count == 1 && !engine.isRefreshing }
        try fake.write("", to: "attached")
        engine.disconnect(engine.connectedPhones[0].id)
        try await wait("the empty list") { engine.connectedPhones.isEmpty }
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("disconnect") })
    }

    func testAnotherPhoneAtTheAddressIsRejected() async throws {
        for answered in ["WRONG999", ""] {
            try fake.answer("""
            'devices -l'|'kill-server'|'start-server'|'disconnect 192.0.2.42:38222') ;;
            'mdns services') echo 'adb-FOLD222-xyz _adb-tls-connect._tcp 192.0.2.42:38222';;
            'connect 192.0.2.42:38222') echo 'connected to 192.0.2.42:38222';;
            """ + "\n" + phone("-s 192.0.2.42:38222", serial: answered, model: "Other"))
            let engine = makeEngine()
            engine.open()
            try await wait("the phone") { engine.availablePhones.count == 1 && engine.refreshCount == 1 }
            engine.connect("FOLD222")
            try await wait("the rejection") { engine.phones.first?.errorMessage != nil }
            XCTAssertTrue(engine.connectedPhones.isEmpty)
            XCTAssertTrue(fake.calls.contains("disconnect 192.0.2.42:38222"))
            engine.close()
        }
    }

    func testPortThatDoesNotSpeakADBLeavesNothingBehind() async throws {
        for (state, isLetGo) in [("offline", true), ("unauthorized", false)] {
            try fake.write("", to: "attached")
            let attached = fake.path("attached").path
            try fake.answer("""
            'devices -l') cat '\(attached)';;
            'kill-server'|'start-server') ;;
            'mdns services') echo 'adb-FOLD222-xyz _adb-tls-connect._tcp 192.0.2.42:38222';;
            'connect '*) echo "$2 \(state)" > '\(attached)'; echo "connected to $2";;
            'disconnect '*) : > '\(attached)';;
            """)
            let engine = makeEngine()
            engine.open()
            try await wait("the phone") { engine.availablePhones.count == 1 && engine.refreshCount == 1 }
            engine.connect("FOLD222")
            try await wait("the failure") { engine.phones.first?.errorMessage != nil }
            XCTAssertEqual(fake.calls.contains("disconnect 192.0.2.42:38222"), isLetGo, state)
            engine.close()
        }
    }

    func testRejectionLeavesAConnectionThatWasThereBefore() async throws {
        try fake.answer("""
        'devices -l') echo '192.0.2.42:38222 device transport_id:30';;
        'mdns services') echo 'adb-FOLD222-xyz _adb-tls-connect._tcp 192.0.2.42:38222';;
        'connect 192.0.2.42:38222') echo 'already connected to 192.0.2.42:38222';;
        """ + "\n" + phone("-t 30", serial: "WRONG999", model: "Other"))
        let engine = makeEngine()
        engine.open()
        try await wait("the phone") { engine.availablePhones.count == 1 && engine.refreshCount == 1 }
        engine.connect(engine.availablePhones[0].id)
        try await wait("the rejection") { engine.availablePhones.first?.errorMessage != nil }
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("disconnect") })
    }

    /// `host:port` can come to mean another phone, which ADB shows by a new transport id.
    func testNewTransportIsAskedAgainAndNeverDisconnectedForTheOldPhone() async throws {
        try fake.write("192.0.2.88:40000 device transport_id:10\n", to: "attached")
        try fake.answer("""
        'devices -l') cat '\(fake.path("attached").path)';;
        'mdns services'|disconnect*) ;;
        """ + "\n"
            + phone("-t 10", serial: "SER1", model: "PhoneOne")
            + phone("-t 11", serial: "SER2", model: "PhoneTwo"))
        let engine = makeEngine()
        engine.open()
        try await wait("the first phone") { engine.connectedPhones.first?.hardwareSerial == "SER1" }
        let first = engine.connectedPhones[0].id
        try fake.write("192.0.2.88:40000 device transport_id:11\n", to: "attached")
        engine.disconnect(first)
        try await wait("the second phone") { engine.connectedPhones.first?.hardwareSerial == "SER2" }
        XCTAssertEqual(engine.connectedPhones[0].displayName, "PhoneTwo")
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("disconnect") })
    }

    // MARK: Stars

    /// Connects the fold once, stars it, and leaves nothing attached.
    private func starFold() async throws {
        let engine = makeEngine()
        engine.open()
        try await wait("both phones") { engine.availablePhones.count == 2 && engine.refreshCount == 1 }
        engine.toggleStar("FOLD222")
        try await refresh(engine)
        XCTAssertTrue(engine.connectedPhones.isEmpty, "Starring must not connect at once")
        engine.close()
        fake.forgetCalls()
    }

    func testOpeningThePageConnectsOnlyTheStarredPhoneEvenIfItAppearsLate() async throws {
        try scriptTwoPhones()
        try await starFold()
        let advertised = try String(contentsOf: fake.path("advertised"), encoding: .utf8)
        try fake.write("", to: "advertised")
        let engine = makeEngine()
        engine.open()
        try await wait("the first look") { engine.refreshCount == 1 && !engine.isRefreshing }
        XCTAssertTrue(engine.phones.isEmpty)
        try fake.write(advertised, to: "advertised")
        try await refresh(engine)
        try await wait("the starred phone") { engine.connectedPhones.count == 1 }
        XCTAssertEqual(engine.connectedPhones[0].displayName, "Test Fold")
        XCTAssertFalse(fake.calls.contains("connect 192.0.2.55:41200"))
    }

    func testStarredPhoneConnectsWithoutThePageAndTheEngineStopsAgain() async throws {
        try scriptTwoPhones()
        try await starFold()
        let engine = makeEngine()
        engine.connectStarredPhones()
        try await wait("the pass to end") { engine.isIdle }
        XCTAssertEqual(fake.calls.filter { $0.hasPrefix("connect") }, ["connect 192.0.2.42:38222"])
        XCTAssertFalse(fake.calls.contains("kill-server"), "Nobody is watching, so the shared server stays up")
        let asked = fake.calls.count
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(fake.calls.count, asked, "Nothing runs after the pass")
    }

    func testNothingRunsWithoutAStar() async throws {
        try scriptTwoPhones()
        let engine = makeEngine()
        engine.connectStarredPhones()
        XCTAssertTrue(engine.isIdle)
        XCTAssertTrue(fake.calls.isEmpty)
    }

    func testPassGivesUpOnAStarredPhoneThatIsAway() async throws {
        try scriptTwoPhones()
        try await starFold()
        try fake.write("", to: "advertised")
        let engine = makeEngine()
        engine.connectStarredPhones()
        try await wait("the pass to end") { engine.isIdle }
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("connect") })
    }

    /// Without the page the phone's ports are not scanned; its last Tailscale address gets one try.
    func testPassTriesOnlyTheLastTailscaleAddress() async throws {
        KnownAndroidPhone.save([KnownAndroidPhone(
            id: "FOLD222", displayName: "Test Fold", hardwareSerial: "FOLD222",
            tailnetIP: "127.0.0.1", lastEndpoint: "127.0.0.1:41234", autoConnect: true
        )], to: fake.defaults)
        try fake.answer("'devices -l'|'mdns services') ;;\n'connect 127.0.0.1:41234') echo 'failed to connect'; exit 1;;")
        let engine = makeEngine(tailnet: [TailnetPhone(name: "Test Fold", address: "127.0.0.1")])
        engine.connectStarredPhones()
        try await wait("the pass to end") { engine.isIdle }
        XCTAssertEqual(fake.calls.filter { $0.hasPrefix("connect") }, ["connect 127.0.0.1:41234"])
    }

    func testPhoneDisconnectedByHandStaysDisconnected() async throws {
        try scriptTwoPhones()
        try await starFold()
        let engine = makeEngine()
        engine.open()
        try await wait("the starred phone") { engine.connectedPhones.count == 1 }
        engine.disconnect("FOLD222")
        try await wait("the disconnect") { engine.connectedPhones.isEmpty && engine.availablePhones.count == 2 }
        fake.forgetCalls()
        engine.connectStarredPhones()
        try await refresh(engine)
        engine.close()
        engine.connectStarredPhones()
        XCTAssertTrue(engine.isIdle)
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("connect") })
    }

    // MARK: Pairing

    func testPairingConnectsOnlyTheScannedPhoneAndHidesThePassword() async throws {
        try fake.write("192.0.2.10:35555 device\n", to: "attached")
        let attached = fake.path("attached").path
        let name = fake.path("name").path
        try fake.answer("""
        'devices -l') cat '\(attached)';;
        'mdns services')
          if test -f '\(name)'; then
            echo "$(cat '\(name)') _adb-tls-pairing._tcp 192.0.2.2:37111"
            echo 'studio-wrong _adb-tls-pairing._tcp 192.0.2.3:39999'
            echo 'adb-OLD000-zzz _adb-tls-connect._tcp 192.0.2.2:38111'
            echo 'adb-NEW999-abc _adb-tls-connect._tcp 192.0.2.2:38222'
          fi;;
        'pair 192.0.2.2:37111') read -r secret; echo "$secret" > '\(fake.path("secret").path)'
          echo 'Successfully paired to 192.0.2.2:37111 [guid=adb-NEW999-abc]';;
        'connect 192.0.2.2:38222') echo '192.0.2.2:38222 device' >> '\(attached)'; echo connected;;
        """ + "\n"
            + phone("-s 192.0.2.10:35555", serial: "EXIST111", model: "ExistingPhone")
            + phone("-s 192.0.2.2:38222", serial: "NEW999", model: "FreshPhone", name: "Fresh Phone"))
        let engine = makeEngine()
        engine.open()
        try await wait("the existing phone") { engine.connectedPhones.count == 1 }
        engine.startPairing()
        try await wait("the QR code") { engine.qrPayload != nil }
        let payload = try XCTUnwrap(engine.qrPayload)
        XCTAssertTrue(payload.hasPrefix("WIFI:T:ADB;S:studio-") && payload.hasSuffix(";;"))
        let password = payload.components(separatedBy: "P:")[1].components(separatedBy: ";")[0]
        try fake.write(payload.components(separatedBy: "S:")[1].components(separatedBy: ";")[0], to: "name")
        try await wait("the pairing") { engine.pairingPhase == .succeeded }
        XCTAssertEqual(engine.connectedPhones.count, 2)
        XCTAssertEqual(engine.pairingStatus, "Connected Fresh Phone")
        XCTAssertNil(engine.qrPayload)

        XCTAssertEqual(try String(contentsOf: fake.path("secret"), encoding: .utf8), password + "\n")
        XCTAssertFalse(engine.log.contains(password))
        XCTAssertFalse(fake.calls.contains { $0.contains(password) }, "The password must not show in the process list")
        XCTAssertFalse(fake.calls.contains { $0.contains("38111") || $0.contains("39999") }, "Only the scanned phone")
        XCTAssertFalse(fake.calls.contains("kill-server"))
        XCTAssertEqual(engine.phones.first { $0.endpoint == "192.0.2.2:38222" }?.autoConnect, false)
    }

    func testAnotherPhoneThatAttachesDoesNotCompleteThePairing() async throws {
        try fake.write("", to: "attached")
        let attached = fake.path("attached").path
        try fake.answer("""
        'devices -l') cat '\(attached)';;
        'kill-server'|'start-server') ;;
        'mdns services') echo 'studio-other _adb-tls-pairing._tcp 192.0.2.3:39999';;
        """ + "\n" + phone("-s 192.0.2.10:35555", serial: "STAR111", model: "StarredPhone"))
        let engine = makeEngine()
        engine.open()
        try await wait("the first look") { engine.refreshCount == 1 && !engine.isRefreshing }
        engine.startPairing()
        try await wait("the QR code") { engine.qrPayload != nil }
        // A starred phone comes back while the code is shown and nobody has scanned it.
        try fake.write("192.0.2.10:35555 device\n", to: "attached")
        try await refresh(engine)
        let looks = fake.calls.filter { $0 == "mdns services" }.count
        try await wait("two more looks for the scan") { self.fake.calls.filter { $0 == "mdns services" }.count >= looks + 2 }
        XCTAssertEqual(engine.connectedPhones.count, 1)
        XCTAssertEqual(engine.pairingPhase, .scanning)
        XCTAssertNotNil(engine.qrPayload)
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("pair") })
    }

    // MARK: Phone controls

    /// One phone on USB and Wi-Fi. `apps` lists what is installed; the files `allowed-…` are grants.
    private func scriptControls(apps: [String], grant: String = "touch \"$folder/allowed-$6\"") throws {
        try fake.write(apps.map { "package:\($0)\n" }.joined(), to: "apps")
        var body = """
        'devices -l') echo "R5TEST device transport_id:1"; echo "192.0.2.42:38222 device transport_id:2";;
        'mdns services') ;;
        *' shell pm list packages dev.tailops.companion') cat "$folder/apps";;
        *' shell dumpsys package '*)
          if [ -e "$folder/allowed-$6" ]; then echo ' android.permission.WRITE_SECURE_SETTINGS: granted=true'
          elif [ ! -e "$folder/old-$6" ]; then echo ' android.permission.WRITE_SECURE_SETTINGS: granted=false'; fi;;
        *' shell pm grant '*) \(grant);;

        """
        for id in ["1", "2"] { body += phone("-t \(id)", serial: "R5TEST", model: "TestPhone") }
        try fake.answer(body.replacingOccurrences(of: "$folder", with: fake.folder.path))
    }

    private var grants: [String] { fake.calls.filter { $0.contains("pm grant") } }

    func testAllowingPhoneControlsCoversBothBuildsAndBothRows() async throws {
        let builds = ["dev.tailops.companion", "dev.tailops.companion.dev"]
        try scriptControls(apps: builds + ["dev.tailops.companion.other"])
        try fake.write("", to: "allowed-dev.tailops.companion")
        let engine = makeEngine()
        engine.open()
        try await wait("the answer on both rows") { engine.connectedPhones.map(\.controls) == [.notAllowed, .notAllowed] }
        XCTAssertTrue(grants.isEmpty, "Nothing is granted without a click")

        engine.allowPhoneControls(engine.connectedPhones[0].id)
        XCTAssertEqual(engine.connectedPhones.map(\.controls), [.allowing, .allowing])
        try await wait("the grant") { engine.connectedPhones.map(\.controls) == [.allowed, .allowed] }
        XCTAssertEqual(grants.count, 1, "The build that had it already is left alone")
        XCTAssertTrue(grants[0].hasSuffix("shell pm grant dev.tailops.companion.dev android.permission.WRITE_SECURE_SETTINGS"))

        // Removed on the phone meanwhile: a refresh notices.
        try FileManager.default.removeItem(at: fake.path("allowed-dev.tailops.companion"))
        engine.refresh()
        try await wait("the missing permission") { engine.connectedPhones.map(\.controls) == [.notAllowed, .notAllowed] }
    }

    func testPhoneAppInstalledLaterIsFoundByARefresh() async throws {
        try scriptControls(apps: [])
        let engine = makeEngine()
        engine.open()
        try await wait("the answer") { engine.connectedPhones.first?.controls == .noApp }
        try fake.write("package:dev.tailops.companion.dev\n", to: "apps")
        engine.refresh()
        try await wait("the app") { engine.connectedPhones.first?.controls == .notAllowed }
    }

    func testBuildThatIsTooOldIsNotGranted() async throws {
        try scriptControls(apps: ["dev.tailops.companion", "dev.tailops.companion.dev"])
        try fake.write("", to: "old-dev.tailops.companion")
        let engine = makeEngine()
        engine.open()
        try await wait("the answer") { engine.connectedPhones.first?.controls == .notAllowed }
        engine.allowPhoneControls(engine.connectedPhones[0].id)
        try await wait("the grant") { engine.connectedPhones.first?.controls == .allowed }
        XCTAssertEqual(grants.count, 1)
        XCTAssertTrue(grants[0].contains("dev.tailops.companion.dev "))
        XCTAssertTrue(engine.log.contains("is too old for phone controls"))
    }

    func testRefusedPermissionCanBeRetried() async throws {
        try scriptControls(apps: ["dev.tailops.companion"], grant: "exit 255")
        let engine = makeEngine()
        engine.open()
        try await wait("the answer") { engine.connectedPhones.first?.controls == .notAllowed }
        for attempt in 1...2 {
            engine.allowPhoneControls(engine.connectedPhones[0].id)
            try await wait("the refusal") { engine.connectedPhones.first?.controls == .failed }
            XCTAssertEqual(grants.count, attempt)
        }
    }

    func testAnotherPhoneOnTheSameConnectionIsNotGranted() async throws {
        try scriptControls(apps: ["dev.tailops.companion"])
        let engine = makeEngine()
        engine.open()
        try await wait("the answer") { engine.connectedPhones.first?.controls == .notAllowed }
        let script = try String(contentsOf: fake.path("adb"), encoding: .utf8)
        try fake.script(script.replacingOccurrences(of: "echo 'R5TEST'", with: "echo 'OTHER'"))
        engine.allowPhoneControls(engine.connectedPhones[0].id)
        try await wait("the refusal") { engine.connectedPhones.first?.controls == .failed }
        XCTAssertTrue(grants.isEmpty)
    }

    func testPhoneThatHidesItsSerialIsNotGranted() async throws {
        for hidden in ["", "unknown"] {
            try fake.answer("""
            'devices -l') echo '192.0.2.42:38222 device transport_id:2';;
            'mdns services') ;;
            *' shell pm list packages dev.tailops.companion') echo package:dev.tailops.companion;;
            *' shell dumpsys package '*) echo ' android.permission.WRITE_SECURE_SETTINGS: granted=false';;
            *' shell pm grant '*) ;;
            """ + "\n" + phone("-t 2", serial: hidden, model: "Nameless"))
            let engine = makeEngine()
            engine.open()
            try await wait("the answer") { engine.connectedPhones.first?.controls == .notAllowed }
            XCTAssertNil(engine.connectedPhones[0].hardwareSerial)
            engine.allowPhoneControls(engine.connectedPhones[0].id)
            try await wait("the refusal") { engine.connectedPhones.first?.controls == .failed }
            XCTAssertTrue(grants.isEmpty)
            engine.close()
        }
    }

    func testClosingThePageForgetsTheAnswer() async throws {
        try scriptControls(apps: ["dev.tailops.companion"])
        let engine = makeEngine()
        engine.open()
        try await wait("the answer") { engine.connectedPhones.first?.controls == .notAllowed }
        engine.close()
        try fake.write("", to: "allowed-dev.tailops.companion")
        engine.open()
        try await wait("a new answer") { engine.connectedPhones.first?.controls == .allowed }
    }

    // MARK: Reporting to a script or agent

    private func result(_ url: URL) -> [String: Any] {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    func testResultIsPendingThenCancelledWhenThePageCloses() async throws {
        try fake.answer("'devices -l') printf 'R5CX123ABC unauthorized\\nemulator-5554 device\\n';;\n'mdns services') ;;")
        let url = fake.path("result.json")
        let engine = makeEngine()
        engine.report(to: url)
        try await wait("the first look") { engine.refreshCount == 1 }
        XCTAssertEqual(result(url)["state"] as? String, "pending")
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertTrue(engine.log.contains("emulator-5554 is listed but not usable: ADB lists it as ready, but it did not answer"))
        engine.close()
        XCTAssertEqual(result(url)["state"] as? String, "cancelled")
    }

    func testResultIsReadyForADeviceThatAnswersAndStaysReady() async throws {
        try fake.answer("'devices -l') echo 'emulator-5554 device';;\n'mdns services') ;;\n"
            + phone("-s emulator-5554", serial: "EMU", model: "EmulatorPhone"))
        let engine = makeEngine()
        engine.open()
        try await wait("the first look") { engine.refreshCount == 1 && !engine.isRefreshing }
        let url = fake.path("result.json")
        engine.report(to: url)
        try await wait("the result") { self.result(url)["state"] as? String == "ready" }
        XCTAssertEqual(result(url)["device"] as? String, "EmulatorPhone")
        XCTAssertEqual(result(url)["serial"] as? String, "emulator-5554")
        engine.close()
        XCTAssertEqual(result(url)["state"] as? String, "ready")
    }

    func testResultIsFailedWhenADBFails() async throws {
        try fake.script("exit 2")
        let url = fake.path("result.json")
        let engine = makeEngine()
        engine.report(to: url)
        try await wait("the result") { self.result(url)["state"] as? String == "failed" }
        XCTAssertFalse((result(url)["message"] as? String ?? "").isEmpty)
    }

    func testTheWindowThatOpensForARequestDoesNotCancelIt() async throws {
        try fake.answer("'devices -l') echo 'phone unauthorized';;\n'mdns services') ;;")
        let url = fake.path("result.json")
        let engine = makeEngine()
        let window = NSWindow(contentViewController: NSHostingController(rootView: AndroidPhonesSettingsView(engine: engine)))
        window.isReleasedWhenClosed = false
        // As in the app: the page is in the window before the window is on screen.
        engine.report(to: url)
        try await wait("the first look") { engine.refreshCount == 1 }
        XCTAssertEqual(result(url)["state"] as? String, "pending")
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(result(url)["state"] as? String, "pending")
        window.close()
        try await wait("the page to stop") { engine.isIdle }
        XCTAssertEqual(result(url)["state"] as? String, "cancelled")
    }

    func testOnlyAFreshSavedRequestIsAnsweredAndOnlyOnce() async throws {
        try fake.answer("'devices -l') echo 'phone unauthorized';;\n'mdns services') ;;")
        let store = SharedSnapshotStore(baseURLs: [fake.folder])
        let engine = makeEngine()
        engine.answerSavedRequest(from: store)
        XCTAssertTrue(engine.isIdle, "The link alone does nothing")

        let url = fake.path("result.json")
        let server = ProcessInfo.processInfo.environment["ADB_SERVER_SOCKET"]
        try store.savePhonesRequest(TailOpsPhonesRequest(resultPath: url.path, adbServer: server, requestedAt: .now - 90))
        engine.answerSavedRequest(from: store)
        XCTAssertTrue(engine.isIdle)

        try store.savePhonesRequest(TailOpsPhonesRequest(resultPath: url.path, adbServer: server))
        engine.answerSavedRequest(from: store)
        try await wait("the first look") { engine.refreshCount == 1 }
        XCTAssertEqual(result(url)["state"] as? String, "pending")
        XCTAssertNil(try store.takePhonesRequest())

        try store.savePhonesRequest(TailOpsPhonesRequest(resultPath: url.path, adbServer: "tcp:other:1"))
        engine.answerSavedRequest(from: store)
        XCTAssertEqual(result(url)["state"] as? String, "failed")
    }
}
