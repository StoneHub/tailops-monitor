import Foundation
import XCTest
@testable import TailOpsCore
@testable import TailOpsMacViews

final class SharedFleetHealthProviderTests: XCTestCase {
    private let document = Data(
        #"{"schemaVersion":1,"kind":"tailops.host-health","observedAt":"2026-12-23T19:51:14.667Z","collector":{"node":"home-server"},"host":{"warnings":["chat failed"]}}"#.utf8
    )

    func testReadsTheFileTheHostSharesWithoutCredentials() async throws {
        let provider = makeProvider(status: 200, body: document)

        let health = try await provider.health(of: host(dnsName: "home-server.example.ts.net"))

        XCTAssertEqual(health.collector, "home-server")
        XCTAssertEqual(health.warnings, ["chat failed"])
        let request = try XCTUnwrap(StubProtocol.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://home-server.example.ts.net/fleet/host-health.json")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    }

    func testRefusesAnythingButOneSmallHealthDocument() async {
        let named = host(dnsName: "home-server.example.ts.net")
        let oversized = Data(repeating: 0x20, count: SharedFleetHealthProvider.maximumBytes + 1)
        for (label, provider, host) in [
            ("not shared", makeProvider(status: 404, body: document), named),
            ("too large", makeProvider(status: 200, body: oversized), named),
            ("another page", makeProvider(status: 200, body: Data("<html></html>".utf8)), named),
            ("no MagicDNS name", makeProvider(status: 200, body: document), self.host(dnsName: nil)),
        ] {
            do {
                _ = try await provider.health(of: host)
                XCTFail("\(label) was accepted")
            } catch {}
        }
    }

    private func host(dnsName: String?) -> TailnetHost {
        TailnetHost(
            id: "n1", name: "home-server", role: .peer, status: .online, operatingSystem: "linux",
            primaryAddress: "100.64.0.2", magicDNSName: dnsName, lastSeen: nil, services: []
        )
    }

    private func makeProvider(status: Int, body: Data) -> SharedFleetHealthProvider {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        configuration.httpAdditionalHeaders = [StubProtocol.statusHeader: "\(status)", StubProtocol.bodyHeader: body.base64EncodedString()]
        return SharedFleetHealthProvider(configuration: configuration)
    }
}

/// Answers every request from headers its session was given, so tests share no state but the last request.
private final class StubProtocol: URLProtocol {
    static let statusHeader = "X-Stub-Status"
    static let bodyHeader = "X-Stub-Body"
    nonisolated(unsafe) private(set) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.lastRequest = request
        let status = Int(request.value(forHTTPHeaderField: Self.statusHeader) ?? "") ?? 500
        let body = Data(base64Encoded: request.value(forHTTPHeaderField: Self.bodyHeader) ?? "") ?? Data()
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
