import Foundation

/// Finds and runs the Mac's own `adb`, and reads what it prints.
/// The ADB server it talks to is shared with every other Android tool on this Mac.
enum ADB {
    struct Row: Equatable, Sendable {
        let serial: String
        let state: String
        var model: String?
        var transportID: String?
        var isUSB = false
    }

    struct Service: Equatable, Sendable {
        let name: String
        let type: String
        let endpoint: String
        let host: String
    }

    struct Output: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: String
        var text: String { String(decoding: stdout, as: UTF8.self) + stderr }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let selectedPathKey = "selectedADBPath"
    static let connectServiceType = "_adb-tls-connect._tcp"
    static let pairingServiceType = "_adb-tls-pairing._tcp"
    /// Room for a full-size screenshot of a large phone.
    private static let maximumOutputBytes = 64 * 1_024 * 1_024

    static func resolve(explicit: String? = nil, defaults: UserDefaults = .standard) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let environment = ProcessInfo.processInfo.environment
        return [
            explicit,
            defaults.string(forKey: selectedPathKey),
            environment["ANDROID_HOME"].map { $0 + "/platform-tools/adb" },
            environment["ANDROID_SDK_ROOT"].map { $0 + "/platform-tools/adb" },
            home + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb"
        ]
        .compactMap { $0 }
        .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Runs one bounded adb command. A timeout stops only this child, never the ADB server.
    static func run(_ path: String, _ arguments: [String], timeout: TimeInterval) async throws -> Output {
        var environment = ProcessInfo.processInfo.environment
        environment["ADB_MDNS_OPENSCREEN"] = "1"
        // A server started from here must not attach phones nobody chose.
        environment["ADB_MDNS_AUTO_CONNECT"] = "0"
        do {
            let result = try await BoundedProcessRunner().run(
                executableURL: URL(fileURLWithPath: path),
                arguments: arguments,
                environment: environment,
                timeout: timeout,
                maximumStandardOutputBytes: maximumOutputBytes,
                maximumStandardErrorBytes: 1_024 * 1_024
            )
            return Output(
                status: result.terminationStatus,
                stdout: result.stdout,
                stderr: String(decoding: result.stderr, as: UTF8.self)
            )
        } catch BoundedProcessRunnerError.timedOut {
            let command = arguments.first { !$0.hasPrefix("-") } ?? "command"
            throw Failure(message: "adb \(command) did not finish within \(Int(timeout)) seconds and was stopped.")
        }
    }

    // MARK: Reading its output

    static func deviceRows(_ output: String) -> [Row] {
        output.split(separator: "\n").compactMap { line in
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 2,
                  !line.hasPrefix("List of devices"),
                  !line.hasPrefix("*"),
                  !line.hasPrefix("adb:")
            else { return nil }
            var row = Row(serial: words[0], state: words[1])
            for token in words.dropFirst(2) {
                if token.hasPrefix("model:") {
                    row.model = String(token.dropFirst(6)).replacingOccurrences(of: "_", with: " ")
                } else if token.hasPrefix("transport_id:") {
                    row.transportID = String(token.dropFirst(13))
                } else if token.hasPrefix("usb:") {
                    row.isUSB = true
                }
            }
            return row
        }
    }

    static func services(_ output: String) -> [Service] {
        output.split(separator: "\n").compactMap { line in
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count == 3,
                  words[1].hasPrefix("_adb-tls-"),
                  let host = host(ofEndpoint: words[2])
            else { return nil }
            return Service(
                name: words[0],
                type: words[1].trimmingCharacters(in: CharacterSet(charactersIn: ".")),
                endpoint: words[2],
                host: host
            )
        }
    }

    static func isEmulator(_ serial: String) -> Bool {
        serial.hasPrefix("emulator-")
    }

    static func isNetwork(_ serial: String) -> Bool {
        !isEmulator(serial) && (serial.contains(":") || serial.contains("._adb-tls-connect._tcp"))
    }

    static func transport(of serial: String) -> String {
        if isEmulator(serial) { return "emulator" }
        return isNetwork(serial) ? "wifi" : "usb"
    }

    static func host(ofEndpoint endpoint: String) -> String? {
        guard let colon = endpoint.lastIndex(of: ":"), colon != endpoint.startIndex else { return nil }
        return String(endpoint[..<colon])
    }

    /// The Bonjour name inside a serial such as `adb-SERIAL-abc._adb-tls-connect._tcp`.
    static func serviceName(ofSerial serial: String) -> String? {
        guard let range = serial.range(of: "._adb-tls-connect._tcp"), range.lowerBound != serial.startIndex else {
            return nil
        }
        return String(serial[..<range.lowerBound])
    }

    /// Android names its wireless debugging records `adb-<ro.serialno>-<random>`.
    static func hardwareSerial(ofService name: String) -> String? {
        let base = serviceName(ofSerial: name) ?? name
        guard base.hasPrefix("adb-") else { return nil }
        let rest = base.dropFirst(4)
        guard let lastDash = rest.lastIndex(of: "-"), lastDash != rest.startIndex else { return nil }
        return String(rest[..<lastDash])
    }

    static let unansweredReason = "ADB lists it as ready, but it did not answer a shell command within 5 seconds. Wake the phone and check it is still on this network or cable."

    /// Why a device that `adb devices` lists cannot be used yet, in plain words.
    static func unusableReason(state: String) -> String {
        switch state {
        case "unauthorized":
            return "this Mac is not authorized. Unlock the phone and accept the debugging prompt, or pair again."
        case "authorizing":
            return "authorization is still in progress. Check the phone for a prompt."
        case "offline":
            return "the phone is not responding. Wake it, check it is on the same Wi-Fi, or turn Wireless debugging off and on."
        case "connecting":
            return "ADB is still connecting to it."
        case "no":
            return "ADB has no permission to open this USB device. Replug it and accept the prompt on the phone."
        case "recovery", "sideload", "bootloader", "rescue":
            return "it is in \(state) mode, not running Android."
        default:
            return "ADB reports it as \(state), which does not accept shell commands."
        }
    }
}

/// A phone TailOps has seen before. A starred one connects by itself.
struct KnownAndroidPhone: Codable, Equatable, Sendable {
    static let defaultsKey = "knownAndroidDevices.v1"

    var id: String
    var displayName: String
    var model: String?
    var hardwareSerial: String?
    var mdnsServiceName: String?
    var tailnetIP: String?
    var tailnetName: String?
    var lastEndpoint: String?
    var autoConnect: Bool
    var lastConnectedAt: Date?

    static func load(from defaults: UserDefaults) -> [KnownAndroidPhone] {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode([KnownAndroidPhone].self, from: $0) } ?? []
    }

    static func save(_ phones: [KnownAndroidPhone], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(phones) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}

/// Finds phones that advertise wireless debugging on the local network. ADB's own discovery
/// can miss them, so macOS is asked as well.
@MainActor
final class ADBBonjourBrowser: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private var browsers: [NetServiceBrowser] = []
    private var pending: [NetService] = []
    private(set) var services: [ADB.Service] = []
    var onChange: (() -> Void)?

    func start() {
        for type in [ADB.pairingServiceType, ADB.connectServiceType] {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browsers.append(browser)
            browser.searchForServices(ofType: type + ".", inDomain: "local.")
        }
    }

    func stop() {
        onChange = nil
        browsers.forEach { $0.stop(); $0.delegate = nil }
        pending.forEach { $0.stop(); $0.delegate = nil }
        browsers.removeAll()
        pending.removeAll()
        services.removeAll()
    }

    /// One short look around, for a caller that does not keep a browser running.
    static func browse(for duration: Duration = .milliseconds(2_500)) async -> [ADB.Service] {
        let browser = ADBBonjourBrowser()
        browser.start()
        try? await Task.sleep(for: duration)
        let found = browser.services
        browser.stop()
        return found
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        pending.append(service)
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        services.removeAll { $0.name == service.name && $0.type == Self.type(of: service) }
        onChange?()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let hostName = sender.hostName, sender.port > 0 else { return }
        // A numeric IPv4 address saves adb from resolving the name again.
        let host = sender.addresses?.lazy.compactMap(Self.numericIPv4).first ?? hostName
        let type = Self.type(of: sender)
        services.removeAll { $0.name == sender.name && $0.type == type }
        services.append(.init(name: sender.name, type: type, endpoint: "\(host):\(sender.port)", host: host))
        onChange?()
    }

    private static func type(of service: NetService) -> String {
        service.type.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func numericIPv4(_ data: Data) -> String? {
        data.withUnsafeBytes { buffer -> String? in
            guard let base = buffer.baseAddress, data.count >= MemoryLayout<sockaddr>.size else { return nil }
            let address = base.assumingMemoryBound(to: sockaddr.self)
            guard address.pointee.sa_family == AF_INET else { return nil }
            var output = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                address, socklen_t(data.count), &output, socklen_t(output.count), nil, 0, NI_NUMERICHOST
            ) == 0 else { return nil }
            return String(decoding: output.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }
}
