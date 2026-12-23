import Foundation
import XCTest
@testable import TailOpsCore
@testable import TailOpsShared

final class SharedStateTests: XCTestCase {
    private var rootURL: URL!
    private var store: SharedSnapshotStore!

    override func setUpWithError() throws {
        rootURL = FileManager.default.temporaryDirectory
            .appending(path: "SharedStateTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        store = SharedSnapshotStore(baseURLs: [rootURL])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func testAFixClickIsTakenOnceFromEveryFolder() throws {
        let store = SharedSnapshotStore(baseURLs: [rootURL.appending(path: "group"), rootURL.appending(path: "support")])
        try store.saveFixRequest(TailOpsFixRequest(hostID: "peer"))

        let request = try XCTUnwrap(store.takeFixRequest())
        XCTAssertEqual(request.hostID, "peer")
        XCTAssertTrue(request.isFresh())
        XCTAssertNil(try store.takeFixRequest())
    }

    func testSignalURLsUseTailOpsScheme() {
        XCTAssertEqual(TailOpsSettingsOpenSignal.url.scheme, "tailops")
        XCTAssertEqual(TailOpsSettingsOpenSignal.url.host, "settings")
    }
}
