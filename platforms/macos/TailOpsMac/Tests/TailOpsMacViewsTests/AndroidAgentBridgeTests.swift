import Foundation
import XCTest
@testable import TailOpsMacViews

@MainActor
final class AndroidAgentBridgeTests: XCTestCase {
    private var adb: FakeADB!
    private var bridge: AndroidAgentBridge!
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!

    override func setUp() async throws {
        adb = try FakeADB()
        try png.write(to: adb.path("screen.png"))
        bridge = AndroidAgentBridge(adbOverride: adb.url.path, defaults: adb.defaults)
        bridge.discover = { [] }
        try answerWithOneUsablePhone()
    }

    override func tearDown() async throws {
        XCTAssertFalse(adb.calls.contains { $0.contains("kill-server") }, "The bridge never restarts the shared server")
        adb.remove()
    }

    /// One phone that answers, one waiting for approval, one silent emulator, one offline phone.
    private func answerWithOneUsablePhone() throws {
        try adb.answer("""
        'devices -l') printf 'List of devices attached\\n192.168.1.2:38222 device\\nR5CX123ABC unauthorized\\nemulator-5554 device\\nstale:5555 offline\\n';;
        'mdns services') echo 'List of discovered mdns services';;
        '-s 192.168.1.2:38222 get-state') echo device;;
        '-s 192.168.1.2:38222 shell getprop ro.product.model') echo BridgePhone;;
        '-s 192.168.1.2:38222 shell echo hi') echo hi;;
        '-s 192.168.1.2:38222 shell false') exit 1;;
        '-s 192.168.1.2:38222 install -r \(adb.url.path)') echo Success;;
        '-s 192.168.1.2:38222 exec-out screencap -p') cat '\(adb.path("screen.png").path)';;
        'connect 10.0.0.9:5555') echo 'failed to connect';;
        'connect 10.0.0.8:5555') echo "failed to connect to '10.0.0.8:5555': No route to host";;
        """)
    }

    // MARK: --status

    func testStatusSaysWhyADeviceCannotBeUsed() async throws {
        let status = try await bridge.status()

        XCTAssertTrue(status.ready)
        XCTAssertEqual(status.devices.map(\.transport), ["wifi", "usb", "emulator", "wifi"])
        XCTAssertEqual(status.devices.map(\.usable), [true, false, false, false])
        XCTAssertEqual(status.devices[0].model, "BridgePhone")
        XCTAssertNil(status.devices[0].reason)
        XCTAssertTrue(status.devices[1].reason?.contains("not authorized") == true)
        XCTAssertTrue(status.devices[2].reason?.contains("did not answer") == true)
        XCTAssertEqual(status.devices[3].state, "offline")
    }

    /// Scripts and agents parse this, so its shape is fixed.
    func testStatusJSONKeepsItsShape() throws {
        let status = AndroidAgentBridge.Status(adb: "/sdk/adb", ready: true, devices: [
            .init(serial: "192.168.1.2:38222", state: "device", transport: "wifi", usable: true, model: "BridgePhone", reason: nil)
        ])

        XCTAssertEqual(AndroidAgentBridge.json(status), """
        {
          "adb" : "/sdk/adb",
          "devices" : [
            {
              "model" : "BridgePhone",
              "serial" : "192.168.1.2:38222",
              "state" : "device",
              "transport" : "wifi",
              "usable" : true
            }
          ],
          "ready" : true,
          "version" : 1
        }
        """)
    }

    // MARK: MCP

    func testTheServerIntroducesItselfAndListsItsTools() async throws {
        let hello = await rpc("initialize", ["protocolVersion": "2025-03-26"])?["result"] as? [String: Any]
        XCTAssertEqual(hello?["protocolVersion"] as? String, "2025-03-26")
        let notification = await rpc("notifications/initialized", id: nil)
        XCTAssertNil(notification, "Notifications get no reply")
        let tools = (await rpc("tools/list")?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["status", "connect", "adb", "install", "screenshot"])
        let unknown = await rpc("nope")?["error"] as? [String: Any]
        XCTAssertEqual(unknown?["code"] as? Int, -32601)
    }

    func testStatusAndConnectReportThePhoneThatAlreadyAnswers() async throws {
        let status = await tool("status")
        XCTAssertTrue(status.text.contains("BridgePhone"))
        let connected = await tool("connect")
        XCTAssertTrue(connected.text.contains("192.168.1.2:38222"))
        XCTAssertFalse(adb.calls.contains { $0.hasPrefix("connect") })
    }

    func testADBRunsOnTheOneUsablePhoneAndRefusesWhatWouldDropConnections() async throws {
        let echoed = await tool("adb", ["args": ["shell", "echo", "hi"]])
        XCTAssertEqual(echoed.text, "hi\n")
        XCTAssertFalse(echoed.isError)
        XCTAssertTrue(adb.calls.contains("-s 192.168.1.2:38222 shell echo hi"))
        let failed = await tool("adb", ["args": ["shell", "false"]])
        XCTAssertTrue(failed.isError)

        for arguments in [["kill-server"], ["pair"], ["disconnect"], ["tcpip"], ["usb"], ["reconnect"], ["-s", "x", "kill-server"], ["wait-for-device", "disconnect"], ["shell"]] {
            let refused = await tool("adb", ["args": arguments])
            XCTAssertTrue(refused.isError, "\(arguments) must be refused")
        }
        XCTAssertFalse(adb.calls.contains { $0.contains("pair") || $0.contains("disconnect") })
    }

    /// Two phones answer. Nothing in `args` may send a command to another one than `serial` names.
    func testADBNeverRunsOnAnotherPhoneThanTheOneNamed() async throws {
        try answerWithTwoPhones(serials: ["ONE", "TWO"])
        let conflicts = [["-s", "R5TWO"], ["-sR5TWO"], ["-t", "2"], ["-t2"], ["-d"], ["-e"], ["--one-device", "R5TWO"],
                         ["-H", "other"], ["-Hother"], ["-P", "5038"], ["-L", "tcp:5038"], ["-s", "R5ONE", "-s", "R5TWO"], ["-s"]]
        for selector in conflicts {
            let refused = await tool("adb", ["args": selector + ["shell", "input", "tap"], "serial": "R5ONE"])
            XCTAssertTrue(refused.isError, "\(selector) must be refused")
        }
        for selector in [["-t", "2"], ["-d"], ["-sR5TWO"], ["-s", "model:Two"]] {
            let refused = await tool("adb", ["args": selector + ["shell", "input", "tap"]])
            XCTAssertTrue(refused.isError, "\(selector) must be refused")
        }
        let gone = await tool("adb", ["args": ["shell", "input", "tap"], "serial": "R5GONE"])
        XCTAssertTrue(gone.isError && gone.text.contains("R5ONE"), "An unlisted serial gets the list")
        XCTAssertFalse(adb.calls.contains { $0.contains("input tap") })

        for arguments in [["args": ["shell", "input", "tap"], "serial": "R5TWO"],
                          ["args": ["-s", "R5TWO", "shell", "input", "tap"]],
                          ["args": ["-s", "R5TWO", "shell", "input", "tap"], "serial": "R5TWO"]] as [[String: Any]] {
            adb.forgetCalls()
            let ran = await tool("adb", arguments)
            XCTAssertFalse(ran.isError)
            XCTAssertEqual(adb.calls.filter { $0.contains("input tap") }, ["-s R5TWO shell input tap"])
        }
    }

    func testPhonesThatHideTheirSerialAreNeverTakenForOne() async throws {
        for hidden in ["unknown", "", "0123456789ABCDEF", "00000000"] {
            try answerWithTwoPhones(serials: [hidden, hidden])
            let shot = await tool("adb", ["args": ["shell", "input", "tap"]])
            XCTAssertTrue(shot.isError && shot.text.contains("Pass serial"), hidden)
            XCTAssertFalse(adb.calls.contains { $0.contains("input tap") })
        }
    }

    func testTwoEmulatorsAreNeverTakenForOne() async throws {
        try adb.answer("""
        'devices -l') printf 'emulator-5554 device\\nemulator-5556 device\\n';;
        *' get-state') echo device;;
        *' ro.product.model') echo Emulator;;
        *' ro.serialno') echo EMULATOR36X6X11X0;;
        *'shell input tap') ;;
        """)
        let tap = await tool("adb", ["args": ["shell", "input", "tap"]])
        XCTAssertTrue(tap.isError && tap.text.contains("Pass serial"))
    }

    func testARestartingPhoneCanBeWaitedFor() async throws {
        try adb.answer("""
        'devices -l') ;;
        '-s R5ONE wait-for-device') ;;
        """)
        let waited = await tool("adb", ["args": ["wait-for-device"], "serial": "R5ONE"])
        XCTAssertFalse(waited.isError)
    }

    func testInstallNeedsAnAbsolutePath() async throws {
        let installed = await tool("install", ["path": adb.url.path])
        XCTAssertEqual(installed.text, "Installed adb on 192.168.1.2:38222.")
        let relative = await tool("install", ["path": "relative.apk"])
        XCTAssertTrue(relative.isError)
    }

    func testScreenshotReturnsAnImageAndCanSaveTheFullOne() async throws {
        let saved = adb.path("full.png")
        let full = await tool("screenshot", ["max_dimension": 0, "save_path": saved.path])
        XCTAssertEqual(full.content.first?["mimeType"] as? String, "image/png")
        XCTAssertEqual(full.image, png)
        XCTAssertEqual(try Data(contentsOf: saved), png)
        let reduced = await tool("screenshot")
        XCTAssertEqual(reduced.content.first?["mimeType"] as? String, "image/jpeg")
    }

    func testAFoldedPhoneListedTwiceIsCapturedOnTheDisplayThatIsOn() async throws {
        let displays = """
          DisplayDeviceInfo{"Built-in Screen": uniqueId="local:4630946722019192211", 2256 x 2504, modeId 1, renderFrameRate 60.00001, type INTERNAL, state OFF, committedState OFF, installOrientation 3}
          DisplayDeviceInfo{"Built-in Screen": uniqueId="local:4630946379103915412", 1080 x 2520, modeId 3, renderFrameRate 60.00001, type INTERNAL, state ON, committedState ON, installOrientation 0}
        """
        try adb.write(displays, to: "displays")
        XCTAssertEqual(AndroidAgentBridge.activeDisplayID(displays), "4630946379103915412")
        try adb.answer("""
        'devices -l') printf 'List of devices attached\\n192.168.1.2:38222 device\\nadb-fold._adb-tls-connect._tcp device\\n';;
        '-s '*' get-state') echo device;;
        '-s '*' shell getprop ro.product.model') echo FoldPhone;;
        '-s '*' shell getprop ro.serialno') echo SAMEPHONE;;
        '-s 192.168.1.2:38222 exec-out screencap -p') echo '[Warning] Multiple displays were found'; cat '\(adb.path("screen.png").path)';;
        '-s 192.168.1.2:38222 shell dumpsys display') cat '\(adb.path("displays").path)';;
        '-s 192.168.1.2:38222 exec-out screencap -p -d 4630946379103915412') cat '\(adb.path("screen.png").path)';;
        """)

        let shot = await tool("screenshot", ["max_dimension": 0])

        XCTAssertEqual(shot.image, png)
        XCTAssertTrue(adb.calls.contains("-s 192.168.1.2:38222 exec-out screencap -p -d 4630946379103915412"))
    }

    func testConnectExplainsAWrongPortAndABlockedServer() async throws {
        let wrongPort = await tool("connect", ["endpoint": "10.0.0.9:5555"])
        XCTAssertTrue(wrongPort.isError)
        XCTAssertTrue(wrongPort.text.contains("not the debugging port"))
        let malformed = await tool("connect", ["endpoint": "not an endpoint"])
        XCTAssertTrue(malformed.isError)
        let blocked = await tool("connect", ["endpoint": "10.0.0.8:5555"])
        XCTAssertTrue(blocked.text.contains("Local Network permission"))
    }

    func testConnectTriesTheStarredPhoneFirstAndNeverAPairingPort() async throws {
        KnownAndroidPhone.save([
            KnownAndroidPhone(id: "STAR123", displayName: "StarPhone", hardwareSerial: "STAR123",
                              mdnsServiceName: "adb-STAR123-abc", autoConnect: true)
        ], to: adb.defaults)
        let joined = adb.path("joined").path
        try adb.answer("""
        'devices -l') echo 'List of devices attached'; if test -f '\(joined)'; then echo '192.168.1.9:40009 device'; fi;;
        'mdns services') echo 'List of discovered mdns services';;
        'connect 192.168.1.9:40009') touch '\(joined)'; echo connected;;
        '-s 192.168.1.9:40009 get-state') echo device;;
        '-s 192.168.1.9:40009 shell getprop ro.product.model') echo StarPhone;;
        """)
        bridge.discover = {
            [.init(name: "adb-x", type: ADB.pairingServiceType, endpoint: "192.168.1.8:37000", host: "192.168.1.8"),
             .init(name: "adb-other-xyz", type: ADB.connectServiceType, endpoint: "192.168.1.8:40002", host: "192.168.1.8"),
             .init(name: "adb-STAR123-abc", type: ADB.connectServiceType, endpoint: "192.168.1.9:40009", host: "192.168.1.9")]
        }

        let device = try await bridge.connect(endpoint: nil, timeout: 5, openWindow: false)

        XCTAssertEqual(device.serial, "192.168.1.9:40009")
        XCTAssertEqual(device.model, "StarPhone")
        XCTAssertEqual(adb.calls.filter { $0.hasPrefix("connect") }, ["connect 192.168.1.9:40009"])
    }

    /// With no phone to reuse, the Phones page opens and its result becomes the answer.
    func testConnectOpensThePhonesPageAndReturnsItsResult() async throws {
        try answerWithNoPhones()
        bridge.openPhonesPage = { try Data(#"{"version":1,"state":"ready","device":"Picked","serial":"192.168.1.4:40001"}"#.utf8).write(to: $0) }
        let ready = await tool("connect", ["timeout_seconds": 5])
        XCTAssertFalse(ready.isError)
        XCTAssertTrue(ready.text.contains("192.168.1.4:40001") && ready.text.contains("Picked"))

        bridge.openPhonesPage = { try Data(#"{"version":1,"state":"cancelled"}"#.utf8).write(to: $0) }
        let cancelled = await tool("connect", ["timeout_seconds": 5])
        XCTAssertTrue(cancelled.isError && cancelled.text.contains("was closed"))

        bridge.openPhonesPage = { _ in }
        let silent = await tool("connect", ["timeout_seconds": 1])
        XCTAssertTrue(silent.isError && silent.text.contains("within 1 seconds"))
    }

    func testWithoutAPhoneTheToolsSayToConnectFirst() async throws {
        try answerWithNoPhones()
        bridge.openPhonesPage = { _ in XCTFail("open_window false must not open anything") }
        let connect = await tool("connect", ["open_window": false])
        XCTAssertTrue(connect.isError)
        let command = await tool("adb", ["args": ["shell", "ls"]])
        XCTAssertTrue(command.text.contains("Call connect first"))
    }

    // MARK: Helpers

    private func answerWithTwoPhones(serials: [String]) throws {
        try adb.answer("""
        'devices -l') printf 'R5ONE device usb:1-1 model:One transport_id:1\\nR5TWO device usb:1-2 model:Two transport_id:2\\n';;
        '-s R5'*' get-state') echo device;;
        '-s R5'*' shell getprop ro.product.model') echo SamePhone;;
        '-s R5ONE shell getprop ro.serialno') echo '\(serials[0])';;
        '-s R5TWO shell getprop ro.serialno') echo '\(serials[1])';;
        *'shell input tap') ;;
        """)
    }

    private func answerWithNoPhones() throws {
        try adb.answer("""
        'devices -l') echo 'List of devices attached';;
        'mdns services') echo 'List of discovered mdns services';;
        """)
    }

    private func rpc(_ method: String, _ parameters: [String: Any] = [:], id: Any? = 1) async -> [String: Any]? {
        var message: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": parameters]
        if let id { message["id"] = id }
        return await bridge.handle(message)
    }

    private struct ToolResult {
        let content: [[String: Any]]
        let isError: Bool
        var text: String { content.compactMap { $0["text"] as? String }.joined() }
        var image: Data? { (content.first?["data"] as? String).flatMap { Data(base64Encoded: $0) } }
    }

    private func tool(_ name: String, _ arguments: [String: Any] = [:]) async -> ToolResult {
        let result = await rpc("tools/call", ["name": name, "arguments": arguments])?["result"] as? [String: Any] ?? [:]
        return ToolResult(content: result["content"] as? [[String: Any]] ?? [], isError: result["isError"] as? Bool ?? true)
    }
}
