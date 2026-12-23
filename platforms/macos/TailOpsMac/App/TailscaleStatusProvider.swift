import Foundation
import TailOpsCore

protocol TailscaleStatusProviding: Sendable {
    func statusJSON() async throws -> Data
}

protocol TailscalePingProviding: Sendable {
    func pingSummary(for host: TailnetHost) async throws -> TailnetPingSummary?
}

protocol TaildropFileTransferProviding: Sendable {
    func send(fileURL: URL, to host: TailnetHost) async throws
}

protocol TaildropTargetProviding: Sendable {
    func targets() async throws -> [TaildropTarget]
}

struct ProcessTailscaleStatusProvider: TailscaleStatusProviding {
    private let runner = TailscaleCommandRunner()

    func statusJSON() async throws -> Data {
        try await runner.run(arguments: ["status", "--json"]).stdout
    }
}

struct ProcessTailscalePingProvider: TailscalePingProviding {
    private let runner = TailscaleCommandRunner()
    private let parser = TailnetPingOutputParser()

    func pingSummary(for host: TailnetHost) async throws -> TailnetPingSummary? {
        guard let target = host.primaryAddress ?? host.magicDNSName else {
            return nil
        }

        let result = try await runner.run(arguments: [
            "ping",
            "--c", "6",
            "--timeout", "1500ms",
            "--until-direct=false",
            target
        ])
        let output = String(data: result.stdout, encoding: .utf8) ?? ""
        return parser.parse(output)
    }
}

struct ProcessTaildropFileTransferProvider: TaildropFileTransferProviding {
    private let runner = TailscaleCommandRunner()

    func send(fileURL: URL, to host: TailnetHost) async throws {
        guard let target = host.primaryAddress ?? host.magicDNSName else {
            throw TailscaleStatusError.commandFailed("No Tailscale address for \(host.name).")
        }

        _ = try await runner.run(arguments: [
            "file",
            "cp",
            fileURL.path,
            "\(target):"
        ], timeout: 10 * 60)
    }

    func send(fileURLs: [URL], to target: TaildropTarget) async throws {
        guard !fileURLs.isEmpty else { return }

        _ = try await runner.run(arguments: [
            "file",
            "cp"
        ] + fileURLs.map(\.path) + ["\(target.address):"], timeout: 10 * 60)
    }
}

struct ProcessTaildropTargetProvider: TaildropTargetProviding {
    private let runner = TailscaleCommandRunner()
    private let parser = TaildropTargetsParser()

    func targets() async throws -> [TaildropTarget] {
        let result = try await runner.run(arguments: ["file", "cp", "--targets"])
        let output = String(data: result.stdout, encoding: .utf8) ?? ""
        return parser.parse(output)
    }
}

struct TailscaleCommandRunner: Sendable {
    private let processRunner = BoundedProcessRunner()
    private let candidateExecutablePaths = [
        "/usr/local/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/bin/tailscale",
    ]

    func run(
        arguments: [String],
        timeout: TimeInterval = 20
    ) async throws -> (stdout: Data, stderr: Data) {
        guard let executableURL = candidateExecutablePaths
            .map(URL.init(fileURLWithPath:))
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) })
        else {
            throw TailscaleStatusError.executableNotFound(candidateExecutablePaths)
        }

        let result: BoundedProcessResult
        do {
            result = try await processRunner.run(
                executableURL: executableURL,
                arguments: arguments,
                timeout: timeout,
                maximumStandardOutputBytes: 8 * 1_024 * 1_024,
                maximumStandardErrorBytes: 256 * 1_024
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TailscaleStatusError.commandFailed(error.localizedDescription)
        }

        let command = "tailscale \(arguments.first ?? "")"
        guard result.terminationStatus == 0 else {
            let message = String(decoding: result.stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw TailscaleStatusError.commandFailed(
                message.isEmpty ? "\(command) exited with status \(result.terminationStatus)." : message
            )
        }
        guard !result.stdoutWasTruncated else {
            throw TailscaleStatusError.commandFailed("\(command) produced more output than TailOps accepts.")
        }

        return (result.stdout, result.stderr)
    }
}

enum TailscaleStatusError: LocalizedError {
    case executableNotFound([String])
    case commandFailed(String?)

    var errorDescription: String? {
        switch self {
        case .executableNotFound(let paths):
            return "Tailscale CLI not found. Checked: \(paths.joined(separator: ", "))"
        case .commandFailed(let message):
            return message?.isEmpty == false ? message : "The Tailscale CLI failed."
        }
    }
}

protocol FleetHealthProviding: Sendable {
    func health(of host: TailnetHost) async throws -> TailnetNodeHealth
}

/// Reads a Linux node's health-only tailopsd document from the one file it shares on the
/// tailnet with Tailscale Serve. TailOps does not log in to the node, and the request
/// carries no cookies or credentials.
struct SharedFleetHealthProvider: FleetHealthProviding {
    /// Where a node shares the file with `tailscale serve --set-path`.
    static let path = "/fleet/host-health.json"
    static let maximumBytes = 64 * 1_024
    private let parser = TailnetNodeHealthParser()
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    /// Nil without a MagicDNS name, which the HTTPS certificate is issued for.
    static func url(for host: TailnetHost) -> URL? {
        guard let dnsName = host.magicDNSName, !dnsName.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = dnsName
        components.path = path
        return components.url
    }

    func health(of host: TailnetHost) async throws -> TailnetNodeHealth {
        guard let url = Self.url(for: host) else {
            throw TailscaleStatusError.commandFailed("\(host.name) has no MagicDNS name.")
        }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw TailscaleStatusError.commandFailed("\(host.name) does not share its health.")
        }
        guard data.count <= Self.maximumBytes else {
            throw TailscaleStatusError.commandFailed("\(host.name) returned an oversized health document.")
        }
        return try parser.parse(data)
    }
}

/// Which Linux nodes TailOps asks for health. Only the host app reads this, so it lives
/// in the app's own defaults rather than the shared App Group.
enum FleetHealthSettings {
    /// Named when the reading came over SSH; a new name would drop the saved list.
    static let sourcesKey = "FleetHealthSSHHosts"

    static func sources(in defaults: UserDefaults = .standard) -> [String] {
        (defaults.string(forKey: sourcesKey) ?? "")
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map(String.init)
    }
}
