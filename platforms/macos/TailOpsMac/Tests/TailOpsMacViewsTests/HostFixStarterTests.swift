import Foundation
import XCTest
@testable import TailOpsCore
@testable import TailOpsMacViews
@testable import TailOpsShared

@MainActor
final class HostFixStarterTests: XCTestCase {
    private var opened: [URL] = []
    private var shownDetails: [String] = []

    func testAWidgetClickStartsOneThreadInTheProjectAndOpensIt() async throws {
        let threads = FakeThreads()
        let store = InMemoryTailOpsStore(snapshot: TailnetSnapshot(hosts: [Self.host(warning: "t3code failed")]))
        let starter = starter(threads, store)

        try store.saveFixRequest(TailOpsFixRequest(hostID: "peer"))
        await starter.startRequestedFix()

        let start = try XCTUnwrap(threads.starts.first)
        XCTAssertEqual(start.folder, "/projects/home")
        XCTAssertEqual(start.title, "Fix home-server: t3code failed")
        XCTAssertTrue(start.message.contains("do not restart, change or install anything until I say yes"))
        XCTAssertTrue(start.message.contains("- t3code failed"))
        XCTAssertEqual(opened, [FakeThreads.link(1)])

        // The click was used up, so the link alone starts nothing more.
        await starter.startRequestedFix()
        XCTAssertEqual(threads.starts.count, 1)
        XCTAssertEqual(opened.count, 1)
    }

    func testTheLinkAloneAnOldClickOrAnUnknownHostStartsNothing() async throws {
        let threads = FakeThreads()
        let store = InMemoryTailOpsStore(snapshot: TailnetSnapshot(hosts: [Self.host(warning: "t3code failed")]))
        let starter = starter(threads, store)

        await starter.startRequestedFix()
        try store.saveFixRequest(TailOpsFixRequest(hostID: "peer", requestedAt: Date(timeIntervalSinceNow: -61)))
        await starter.startRequestedFix()
        try store.saveFixRequest(TailOpsFixRequest(hostID: "someone-else"))
        await starter.startRequestedFix()

        XCTAssertTrue(threads.starts.isEmpty)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertNil(try store.takeFixRequest())
    }

    func testASecondClickReopensTheThreadUntilTheProblemChanges() async {
        let threads = FakeThreads()
        let starter = starter(threads)

        await starter.start(Self.host(warning: "disk / is 93% full"))
        await starter.start(Self.host(warning: "disk / is 94% full"))
        XCTAssertEqual(threads.starts.count, 1)
        XCTAssertEqual(opened, [FakeThreads.link(1), FakeThreads.link(1)])

        await starter.start(Self.host(warning: "t3code failed"))
        XCTAssertEqual(threads.starts.count, 2)
        XCTAssertEqual(opened.last, FakeThreads.link(2))
    }

    func testClicksWhileAThreadIsStartingAreIgnored() async {
        let threads = FakeThreads(delay: .milliseconds(50))
        let starter = starter(threads)
        let host = Self.host(warning: "t3code failed")

        async let first: Void = starter.start(host)
        async let second: Void = starter.start(host)
        _ = await (first, second)

        XCTAssertEqual(threads.starts.count, 1)
        XCTAssertTrue(starter.starting.isEmpty)
    }

    func testAFailedStartShowsTheReasonAndCanBeTriedAgain() async {
        let threads = FakeThreads(failure: "Start T3 Code, then retry.")
        let starter = starter(threads)
        let host = Self.host(warning: "t3code failed")

        await starter.start(host)
        XCTAssertEqual(starter.failure(for: host), "Start T3 Code, then retry.")
        XCTAssertNil(starter.failure(for: Self.host(warning: "disk / is 93% full")))
        XCTAssertEqual(shownDetails, ["peer"])
        XCTAssertTrue(opened.isEmpty)

        threads.failure = nil
        await starter.start(host)
        XCTAssertNil(starter.failure(for: host))
        XCTAssertEqual(opened.count, 1)
    }

    func testFixIsOffWithoutAProjectFolder() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "HostFixStarterTests"))
        defer { defaults.removePersistentDomain(forName: "HostFixStarterTests") }
        XCTAssertNil(FixSettings.projectFolder(in: defaults))
        defaults.set("  ", forKey: FixSettings.projectFolderKey)
        XCTAssertNil(FixSettings.projectFolder(in: defaults))
        defaults.set("~/Projects/home", forKey: FixSettings.projectFolderKey)
        XCTAssertEqual(FixSettings.projectFolder(in: defaults), NSHomeDirectory() + "/Projects/home")

        let threads = FakeThreads()
        let starter = starter(threads, projectFolder: nil)
        await starter.start(Self.host(warning: "t3code failed"))
        XCTAssertFalse(starter.isAvailable)
        XCTAssertTrue(threads.starts.isEmpty)
    }

    func testT3CodeCommandPassesTheMessageWholeAndOpensTheThreadInTheApp() async throws {
        let folder = try temporaryFolder()
        let command = try T3CodeCommand(executableURL: script(in: folder, """
            if [ "$2" = start ]; then
                printf '%s\\n' "$@" > "$(dirname "$0")/arguments"
                echo '{"threadId":"mcp:1","projectId":"p","runId":"r"}'
            else
                echo '{"thread":{"threadId":"'"$3"'","link":"https://app.t3.codes/threads/env/mcp%3A1"},"messages":[]}'
            fi
            """))

        let link = try await command.startThread(
            inProject: "/projects/home",
            title: "Fix home",
            message: "First line\n$(touch owned) `id` \"quoted\""
        )

        XCTAssertEqual(link.absoluteString, "t3code://threads/env/mcp%3A1")
        XCTAssertEqual(
            try String(contentsOf: folder.appending(path: "arguments"), encoding: .utf8),
            "thread\nstart\n/projects/home\nFirst line\n$(touch owned) `id` \"quoted\"\n--title\nFix home\n--json\n"
        )
    }

    func testT3CodeCommandReportsItsOwnReasonAndAMissingLinkIsNotAFailure() async throws {
        let folder = try temporaryFolder()
        let refusing = try T3CodeCommand(executableURL: script(in: folder, """
            echo 'INFO starting' >&2; echo 'Start T3 Code, then retry.' >&2; exit 1
            """))
        do {
            _ = try await refusing.startThread(inProject: "/p", title: "t", message: "m")
            XCTFail("Expected a failure")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Start T3 Code, then retry.")
        }

        let withoutLink = try T3CodeCommand(executableURL: script(in: folder, """
            [ "$2" = start ] && echo '{"threadId":"mcp:1"}' || exit 1
            """))
        let link = try await withoutLink.startThread(inProject: "/p", title: "t", message: "m")
        XCTAssertEqual(link.absoluteString, "t3code://")

        do {
            _ = try await T3CodeCommand(executableURL: folder.appending(path: "missing"))
                .startThread(inProject: "/p", title: "t", message: "m")
            XCTFail("Expected a failure")
        } catch {
            XCTAssertEqual(error.localizedDescription, "T3 Code is not installed on this Mac.")
        }
    }

    private func starter(
        _ threads: FakeThreads,
        _ store: InMemoryTailOpsStore = InMemoryTailOpsStore(),
        projectFolder: String? = "/projects/home"
    ) -> HostFixStarter {
        HostFixStarter(
            threads: threads,
            store: store,
            projectFolder: { projectFolder },
            openURL: { [weak self] in self?.opened.append($0) },
            showDetails: { [weak self] in self?.shownDetails.append($0) }
        )
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "HostFixStarterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func script(in folder: URL, _ body: String) throws -> URL {
        let url = folder.appending(path: "t3-\(UUID().uuidString)")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private static func host(warning: String) -> TailnetHost {
        TailnetHost(
            id: "peer",
            name: "home-server",
            role: .peer,
            status: .warning,
            operatingSystem: "linux",
            primaryAddress: "100.64.0.2",
            magicDNSName: "home-server.tailnet.ts.net",
            lastSeen: nil,
            services: [],
            health: TailnetNodeHealth(collector: "home-server", observedAt: Date(), warnings: [warning])
        )
    }
}

private final class FakeThreads: AgentThreadStarting, @unchecked Sendable {
    struct Start {
        let folder: String
        let title: String
        let message: String
    }

    private(set) var starts: [Start] = []
    var failure: String?
    private let delay: Duration

    init(failure: String? = nil, delay: Duration = .zero) {
        self.failure = failure
        self.delay = delay
    }

    static func link(_ number: Int) -> URL {
        URL(string: "t3code://threads/env/thread-\(number)")!
    }

    @MainActor
    func startThread(inProject folder: String, title: String, message: String) async throws -> URL {
        if let failure { throw T3CodeCommandError(message: failure) }
        starts.append(Start(folder: folder, title: title, message: message))
        let number = starts.count
        try await Task.sleep(for: delay)
        return Self.link(number)
    }
}
