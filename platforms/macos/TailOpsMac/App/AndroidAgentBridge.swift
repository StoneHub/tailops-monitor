import Foundation
import ImageIO
import TailOpsCore
import TailOpsShared

/// Android tools for scripts and coding agents, run from the TailOps executable without a window.
///
/// Nothing here outlives its caller: `--status` prints once and exits, and `--mcp` serves one
/// agent over stdin/stdout and exits when that agent closes the pipe. No socket, no launch agent.
@MainActor
struct AndroidAgentBridge {
    typealias Failure = ADB.Failure
    typealias Output = ADB.Output

    struct Device: Encodable {
        let serial: String
        let state: String
        let transport: String
        let usable: Bool
        let model: String?
        let reason: String?
    }
    struct Status: Encodable {
        var version = 1
        let adb: String
        let ready: Bool
        let devices: [Device]
    }

    /// Commands that would drop transports other tools rely on, or that carry pairing secrets.
    static let blockedCommands: Set<String> = ["kill-server", "pair", "disconnect", "tcpip", "usb", "reconnect"]
    /// Commands that address the ADB server, not one device, so they take no `-s`.
    static let serverCommands: Set<String> = ["devices", "version", "help", "mdns", "connect", "start-server", "host-features"]
    static let protocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    static let outputLimit = 200_000
    static let blockedServer = "The phone is on this network, but the ADB server on this Mac got “No route to host” reaching it. macOS reports that when the app that started the ADB server lacks Local Network permission. Allow that app under System Settings → Privacy & Security → Local Network, then restart the server once with adb kill-server."

    var adbOverride: String?
    var defaults: UserDefaults = .standard
    /// Finds debugging services on the local network; replaced in tests.
    var discover: () async -> [ADB.Service] = { await ADBBonjourBrowser.browse() }
    /// Opens the Phones page of the TailOps app, which reports to the file; replaced in tests.
    var openPhonesPage: (URL) throws -> Void = { try Self.openInstalledPhonesPage(resultFile: $0) }

    // MARK: ADB

    func adbPath() throws -> String {
        guard let path = ADB.resolve(explicit: adbOverride, defaults: defaults) else {
            throw Failure(message: "ADB was not found. Install Android SDK Platform-Tools, or choose its adb executable in TailOps Settings → Phones.")
        }
        return path
    }

    func run(_ arguments: [String], timeout: TimeInterval) async throws -> Output {
        try await ADB.run(try adbPath(), arguments, timeout: timeout)
    }

    /// A device counts only after it answers a bounded shell command.
    func verify(_ serial: String) async -> String? {
        guard let state = try? await run(["-s", serial, "get-state"], timeout: 5), state.status == 0,
              state.text.trimmingCharacters(in: .whitespacesAndNewlines) == "device",
              let model = try? await run(["-s", serial, "shell", "getprop", "ro.product.model"], timeout: 5),
              model.status == 0 else { return nil }
        let name = model.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    func status() async throws -> Status {
        let inventory = try await run(["devices", "-l"], timeout: 10)
        guard inventory.status == 0 else { throw Failure(message: "adb devices failed: \(inventory.text)") }
        var devices: [Device] = []
        for row in ADB.deviceRows(inventory.text) {
            let transport = ADB.transport(of: row.serial)
            if row.state != "device" {
                devices.append(Device(serial: row.serial, state: row.state, transport: transport, usable: false,
                                      model: nil, reason: ADB.unusableReason(state: row.state)))
            } else if let model = await verify(row.serial) {
                devices.append(Device(serial: row.serial, state: row.state, transport: transport, usable: true,
                                      model: model, reason: nil))
            } else {
                devices.append(Device(serial: row.serial, state: row.state, transport: transport, usable: false,
                                      model: nil, reason: ADB.unansweredReason))
            }
        }
        return Status(adb: try adbPath(), ready: devices.contains { $0.usable }, devices: devices)
    }

    func target(_ serial: String?) async throws -> String {
        if let serial, !serial.isEmpty {
            // `adb -s` also takes patterns such as `model:…`, so only a listed serial counts.
            let listed = ADB.deviceRows(try await run(["devices", "-l"], timeout: 10).text).map(\.serial)
            guard listed.contains(serial) else {
                throw Failure(message: "\(serial) is not connected. " + (listed.isEmpty ? "Call connect first." : "Connected: " + listed.joined(separator: ", ")))
            }
            return serial
        }
        let devices = try await status().devices
        let usable = devices.filter(\.usable)
        if usable.count == 1 { return usable[0].serial }
        if usable.isEmpty {
            let reasons = devices.map { "\($0.serial): \($0.reason ?? $0.state)" }.joined(separator: " ")
            throw Failure(message: "No usable Android device. Call connect first." + (reasons.isEmpty ? "" : " " + reasons))
        }
        // ADB can list one phone twice, once by address and once by its Bonjour name.
        var hardware = Set<String>()
        for device in usable {
            var id = device.serial
            // Emulators of one kind all report the same serial number.
            if !ADB.isEmulator(device.serial), let output = try? await run(["-s", device.serial, "shell", "getprop", "ro.serialno"], timeout: 5), output.status == 0 {
                id = ADB.hardwareSerial(reported: output.text) ?? id
            }
            hardware.insert(id)
        }
        if hardware.count == 1 { return usable[0].serial }
        throw Failure(message: "Several devices are connected. Pass serial, one of: " + usable.map(\.serial).joined(separator: ", "))
    }

    // MARK: Tools

    func connect(endpoint: String?, timeout: TimeInterval, openWindow: Bool) async throws -> Device {
        func usable(_ serial: String? = nil) async throws -> Device? {
            try await status().devices.first { $0.usable && (serial == nil || $0.serial == serial) }
        }
        if let endpoint, !endpoint.isEmpty {
            guard endpoint.range(of: #"^[A-Za-z0-9._\-\[\]:]+:[0-9]{1,5}$"#, options: .regularExpression) != nil else {
                throw Failure(message: "endpoint must be host:port, the IP address and port on the phone's Wireless debugging screen.")
            }
            if let device = try await usable(endpoint) { return device }
            let attempt = try await run(["connect", endpoint], timeout: 10)
            if let device = try await usable(endpoint) { return device }
            if attempt.text.contains("No route to host") { throw Failure(message: Self.blockedServer) }
            throw Failure(message: "\(endpoint) did not answer a shell command. Use the IP address and port from the Wireless debugging screen. The port under “Pair device” is for pairing only and is not the debugging port.")
        }
        if let device = try await usable() { return device }
        // A phone paired earlier advertises its debugging service; no new pairing is needed.
        // ADB's own discovery can miss it, so macOS Bonjour is asked as well.
        var services: [ADB.Service] = []
        if let listed = try? await run(["mdns", "services"], timeout: 5), listed.status == 0 {
            services = ADB.services(listed.text)
        }
        services += await discover()
        let connectServices = prioritizeServices(
            services.filter { $0.type == ADB.connectServiceType },
            known: KnownAndroidPhone.load(from: defaults)
        )
        var tried = Set<String>(), blocked = false
        for service in connectServices where tried.insert(service.endpoint).inserted {
            let attempt = try? await run(["connect", service.endpoint], timeout: 10)
            if let device = try await usable(service.endpoint) { return device }
            if attempt?.text.contains("No route to host") == true { blocked = true }
        }
        // The phone is advertising, yet the ADB server cannot open a socket to it.
        if blocked { throw Failure(message: Self.blockedServer) }
        guard openWindow else {
            throw Failure(message: "No usable Android device, and none paired earlier is advertising on this network.")
        }
        return try await connectThroughPhonesPage(timeout: timeout)
    }

    private func connectThroughPhonesPage(timeout: TimeInterval) async throws -> Device {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: "tailops-result-" + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let result = folder.appending(path: "result.json")
        try openPhonesPage(result)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(300))
            guard let data = try? Data(contentsOf: result),
                  let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            switch value["state"] as? String {
            case "ready":
                guard let serial = value["serial"] as? String else { continue }
                return Device(serial: serial, state: "device", transport: ADB.transport(of: serial),
                              usable: true, model: value["device"] as? String, reason: nil)
            case "failed":
                throw Failure(message: value["message"] as? String ?? "TailOps could not connect.")
            case "cancelled":
                throw Failure(message: "The TailOps Phones page was closed before a phone connected.")
            default:
                continue
            }
        }
        throw Failure(message: "No phone connected within \(Int(timeout)) seconds. The TailOps Phones page may still be open: show its QR code, scan it from Developer options → Wireless debugging → Pair device with QR code, then call status.")
    }

    /// Hands the wish to the app, which is usually running already.
    static func openInstalledPhonesPage(resultFile: URL) throws {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else {
            throw Failure(message: "The Phones page is only available from the installed TailOps app.")
        }
        try SharedSnapshotStore().savePhonesRequest(TailOpsPhonesRequest(
            resultPath: resultFile.path,
            adbServer: ProcessInfo.processInfo.environment["ADB_SERVER_SOCKET"]
        ))
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-a", bundle.path, TailOpsPhonesSignal.url.absoluteString]
        open.standardOutput = FileHandle.nullDevice
        open.standardError = FileHandle.nullDevice
        try open.run()
        open.waitUntilExit()
        guard open.terminationStatus == 0 else { throw Failure(message: "Could not open TailOps.") }
    }

    private func prioritizeServices(
        _ services: [ADB.Service],
        known: [KnownAndroidPhone]
    ) -> [ADB.Service] {
        func rank(_ service: ADB.Service) -> Int {
            let hw = ADB.hardwareSerial(ofService: service.name)
            guard let match = known.first(where: {
                $0.mdnsServiceName == service.name
                    || (hw != nil && ($0.hardwareSerial == hw || $0.id == hw))
            }) else { return 2 }
            return match.autoConnect ? 0 : 1
        }
        return services.enumerated()
            .sorted { lhs, rhs in
                let lRank = rank(lhs.element), rRank = rank(rhs.element)
                return lRank == rRank ? lhs.offset < rhs.offset : lRank < rRank
            }
            .map(\.element)
    }

    func adb(_ arguments: [String], serial: String?, timeout: TimeInterval) async throws -> Output {
        // adb obeys the last selector it is given, so one `-s` may only repeat `serial` or stand in for it.
        var serial = serial.flatMap { $0.isEmpty ? nil : $0 }
        var arguments = arguments[...]
        if arguments.first == "-s" {
            let named = arguments.dropFirst().first
            guard serial == nil || serial == named else {
                throw Failure(message: "args names another device than serial. Pass the device in serial only.")
            }
            serial = named
            arguments = arguments.dropFirst(2)
        }
        guard let command = arguments.first else { throw Failure(message: "args needs an adb command, for example [\"shell\", \"getprop\"].") }
        guard !command.hasPrefix("-") else {
            throw Failure(message: "adb \(command) is not available here. Pass the device in serial, and start args with the command.")
        }
        // adb runs a command that follows `wait-for-…`, so that one is checked.
        let action = arguments.first { !$0.hasPrefix("wait-for-") } ?? command
        if Self.blockedCommands.contains(action) {
            throw Failure(message: "adb \(action) is not available here: it would drop connections other tools rely on, or needs a pairing code.")
        }
        if command == "shell", arguments.count == 1 {
            throw Failure(message: "An interactive shell cannot run here. Pass the command, for example [\"shell\", \"ls\", \"/sdcard\"].")
        }
        if Self.serverCommands.contains(command) { return try await run(Array(arguments), timeout: timeout) }
        // A device that is restarting is not listed, and waiting for it is the point.
        if let serial, command.hasPrefix("wait-for-"), arguments.count == 1 {
            return try await run(["-s", serial, command], timeout: timeout)
        }
        return try await run(["-s", try await target(serial)] + arguments, timeout: timeout)
    }

    func install(path: String, serial: String?) async throws -> String {
        guard path.hasPrefix("/"), FileManager.default.isReadableFile(atPath: path) else {
            throw Failure(message: "path must be an absolute path to a readable .apk file.")
        }
        let device = try await target(serial)
        let output = try await run(["-s", device, "install", "-r", path], timeout: 300)
        guard output.status == 0, output.text.contains("Success") else {
            throw Failure(message: "Install failed on \(device): \(output.text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return "Installed \(URL(fileURLWithPath: path).lastPathComponent) on \(device)."
    }

    struct Screenshot { let data: Data; let mimeType: String; let note: String }

    /// The display that is switched on, from `dumpsys display` (a folded phone lists two).
    static func activeDisplayID(_ dumpsys: String) -> String? {
        for line in dumpsys.split(separator: "\n") where line.contains("DisplayDeviceInfo{") && line.contains(", state ON,") {
            guard let start = line.range(of: "uniqueId=\"local:") else { continue }
            let id = line[start.upperBound...].prefix { $0.isNumber }
            if !id.isEmpty { return String(id) }
        }
        return nil
    }

    private func screencap(_ device: String) async throws -> Data {
        let magic = Data([0x89, 0x50, 0x4E, 0x47])
        let first = try await run(["-s", device, "exec-out", "screencap", "-p"], timeout: 20)
        if first.status == 0, first.stdout.starts(with: magic) { return first.stdout }
        // With several displays screencap prints a warning ahead of the image and may pick the one that is off.
        if let displays = try? await run(["-s", device, "shell", "dumpsys", "display"], timeout: 10), displays.status == 0,
           let id = Self.activeDisplayID(displays.text),
           let chosen = try? await run(["-s", device, "exec-out", "screencap", "-p", "-d", id], timeout: 20),
           chosen.status == 0, chosen.stdout.starts(with: magic) { return chosen.stdout }
        if first.status == 0, let start = first.stdout.range(of: magic) { return Data(first.stdout[start.lowerBound...]) }
        throw Failure(message: "The device did not return a screenshot. \(first.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    func screenshot(serial: String?, maxDimension: Int, savePath: String?) async throws -> Screenshot {
        let device = try await target(serial)
        let png = try await screencap(device)
        var note = "Screenshot of \(device)."
        if let savePath {
            guard savePath.hasPrefix("/") else { throw Failure(message: "save_path must be absolute.") }
            try png.write(to: URL(fileURLWithPath: savePath), options: .atomic)
            note += " Full-size PNG saved to \(savePath)."
        }
        guard maxDimension > 0, let source = CGImageSourceCreateWithData(png as CFData, nil) else {
            return Screenshot(data: png, mimeType: "image/png", note: note)
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxDimension]
        let encoded = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(encoded, "public.jpeg" as CFString, 1, nil) else {
            return Screenshot(data: png, mimeType: "image/png", note: note)
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return Screenshot(data: png, mimeType: "image/png", note: note)
        }
        return Screenshot(data: encoded as Data, mimeType: "image/jpeg", note: note + " Shown at \(image.width)×\(image.height).")
    }

    // MARK: MCP

    static var tools: [[String: Any]] {
        func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
            ["name": name, "description": description,
             "inputSchema": ["type": "object", "properties": properties, "required": required]]
        }
        let serial: [String: Any] = ["type": "string", "description": "Device serial from status. Optional when exactly one device is usable."]
        return [
            tool("status", "List the Android devices ADB knows on this Mac (Wi-Fi, USB, emulator), whether each answers a shell command, and why a listed device is not usable."),
            tool("connect", "Make sure a device is connected and answering. Reuses any usable device, then tries advertised paired phones (starred and known first), then opens the TailOps Phones page for selection, Tailscale reconnect, or QR pairing.", [
                "endpoint": ["type": "string", "description": "host:port from the phone's Wireless debugging screen. Not the pairing port."],
                "timeout_seconds": ["type": "integer", "description": "How long to wait for the Phones page. Default 120, at most 330."],
                "open_window": ["type": "boolean", "description": "Open the TailOps Phones page if nothing else works. Default true."]]),
            tool("adb", "Run one adb command against the connected device and return its output. kill-server, pair, disconnect, tcpip, usb and reconnect are refused.", [
                "args": ["type": "array", "items": ["type": "string"], "description": "Arguments after adb, for example [\"shell\", \"pm\", \"list\", \"packages\"]. Name the device in serial, not here."],
                "serial": serial,
                "timeout_seconds": ["type": "integer", "description": "Default 30, at most 300."]], required: ["args"]),
            tool("install", "Install or update an APK on the connected device.", [
                "path": ["type": "string", "description": "Absolute path to the .apk on this Mac."], "serial": serial], required: ["path"]),
            tool("screenshot", "Capture the device screen as an image.", [
                "serial": serial,
                "max_dimension": ["type": "integer", "description": "Longest side in pixels of the returned JPEG. Default 1600. 0 returns the full PNG."],
                "save_path": ["type": "string", "description": "Absolute path to also save the full-size PNG."]]),
        ]
    }

    static func text(_ string: String, isError: Bool = false) -> [String: Any] {
        ["content": [["type": "text", "text": string]], "isError": isError]
    }

    static func json<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    func call(_ name: String, _ arguments: [String: Any]) async -> [String: Any] {
        func seconds(_ fallback: Int, limit: Int) -> TimeInterval {
            TimeInterval(min(max((arguments["timeout_seconds"] as? Int) ?? fallback, 1), limit))
        }
        let serial = arguments["serial"] as? String
        do {
            switch name {
            case "status":
                return Self.text(Self.json(try await status()))
            case "connect":
                let device = try await connect(
                    endpoint: arguments["endpoint"] as? String,
                    timeout: seconds(120, limit: 330),
                    openWindow: arguments["open_window"] as? Bool ?? true
                )
                return Self.text(Self.json(device))
            case "adb":
                guard let args = arguments["args"] as? [String], !args.isEmpty else { throw Failure(message: "args must be a non-empty array of strings.") }
                let output = try await adb(args, serial: serial, timeout: seconds(30, limit: 300))
                var body = output.text
                if body.count > Self.outputLimit { body = String(body.prefix(Self.outputLimit)) + "\n[output truncated]" }
                if output.status != 0 { body += "\n[adb exited \(output.status)]" }
                return Self.text(body, isError: output.status != 0)
            case "install":
                guard let path = arguments["path"] as? String else { throw Failure(message: "path is required.") }
                return Self.text(try await install(path: path, serial: serial))
            case "screenshot":
                let shot = try await screenshot(serial: serial, maxDimension: (arguments["max_dimension"] as? Int) ?? 1600,
                                                savePath: arguments["save_path"] as? String)
                return ["content": [["type": "image", "data": shot.data.base64EncodedString(), "mimeType": shot.mimeType],
                                    ["type": "text", "text": shot.note]], "isError": false]
            default:
                return Self.text("Unknown tool: \(name)", isError: true)
            }
        } catch {
            return Self.text(error.localizedDescription, isError: true)
        }
    }

    /// One JSON-RPC message in, at most one out. Notifications get no reply.
    func handle(_ message: [String: Any]) async -> [String: Any]? {
        guard let id = message["id"], !(id is NSNull) else { return nil }
        func reply(_ result: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": result] }
        let parameters = message["params"] as? [String: Any] ?? [:]
        switch message["method"] as? String {
        case "initialize":
            let requested = parameters["protocolVersion"] as? String ?? ""
            let version = Self.protocolVersions.contains(requested) ? requested : Self.protocolVersions[0]
            return reply(["protocolVersion": version, "capabilities": ["tools": [String: Any]()],
                          "serverInfo": ["name": "tailops", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"],
                          "instructions": "Android devices connected to this Mac over ADB. Call status first; call connect if no device is usable."])
        case "ping":
            return reply([:])
        case "tools/list":
            return reply(["tools": Self.tools])
        case "tools/call":
            guard let name = parameters["name"] as? String else {
                return ["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Missing tool name"]]
            }
            return reply(await call(name, parameters["arguments"] as? [String: Any] ?? [:]))
        default:
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]]
        }
    }

    /// Serves until the agent closes stdin, then returns so the process can exit.
    func serve() async {
        func send(_ object: [String: Any]) {
            guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
            data.append(0x0A)
            FileHandle.standardOutput.write(data)
        }
        do {
            for try await line in FileHandle.standardInput.bytes.lines {
                guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                    send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
                    continue
                }
                if let response = await handle(message) { send(response) }
            }
        } catch { }
    }

    /// Entry for `--status`, `--mcp`, and `--result-file`. Returns the process exit code.
    static func runCommandLine(_ arguments: [String]) async -> Int32 {
        let bridge = AndroidAgentBridge()
        if arguments.contains("--mcp") { await bridge.serve(); return 0 }
        if let flag = arguments.firstIndex(of: "--result-file") {
            let path = arguments.dropFirst(flag + 1).first ?? ""
            do {
                guard path.hasPrefix("/") else { throw Failure(message: "--result-file needs an absolute path.") }
                try openInstalledPhonesPage(resultFile: URL(fileURLWithPath: path))
                return 0
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                return 2
            }
        }
        do {
            let status = try await bridge.status()
            print(json(status))
            return status.ready ? 0 : 1
        } catch {
            struct Problem: Encodable { var version = 1; var ready = false; let message: String }
            print(json(Problem(message: error.localizedDescription)))
            return 2
        }
    }
}
