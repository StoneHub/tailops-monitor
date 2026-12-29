import Foundation
import XCTest
@testable import TailOpsMacViews

/// Runs the real swap script on throwaway folders. `open`, `codesign` and `pkill` are stand-ins that come first
/// in PATH, so no test launches an app, checks a real signature, or stops the installed widget.
final class TailOpsAppUpdaterTests: XCTestCase {
    private var root: URL!
    private var applications: URL { root.appending(path: "Applications") }
    private var staging: URL { root.appending(path: "staging") }
    private var target: URL { applications.appending(path: "TailOps.app") }
    private var previous: URL { staging.appending(path: "TailOps-previous.app") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "tailops-swap-test-\(UUID().uuidString)")
        try makeApp(target, version: "old")
        try makeApp(staging.appending(path: "TailOps.app"), version: "new")
        try stub("open", #"echo "$1" >> "$ROOT/opened""#)
        try stub("pkill", #"echo "$2" >> "$ROOT/stopped""#)
        try stub("codesign", "exit 0")
    }

    override func tearDownWithError() throws {
        try allowChanges(true, in: applications)
        try FileManager.default.removeItem(at: root)
    }

    func testAnUpdateReplacesTheAppRestartsTheWidgetAndCleansUp() throws {
        XCTAssertEqual(try runSwap(), 0)

        XCTAssertEqual(try version(of: target), "new")
        XCTAssertEqual(try lines("opened"), [target.path])
        XCTAssertEqual(try lines("stopped"), ["TailOpsWidget"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testTheAppReopensWhenItCannotBeMovedAside() throws {
        try allowChanges(false, in: applications)

        XCTAssertEqual(try runSwap(), 1)

        XCTAssertEqual(try version(of: target), "old")
        XCTAssertEqual(try lines("opened"), [target.path])
    }

    func testAnAppThatFailsItsSignatureCheckNeverMoves() throws {
        try stub("codesign", "exit 1")
        try stub("mv", #"echo "$1" >> "$ROOT/moved"; exec /bin/mv "$@""#)

        XCTAssertEqual(try runSwap(), 0)

        XCTAssertEqual(try version(of: target), "old")
        XCTAssertEqual(try lines("moved"), [])
        XCTAssertEqual(try lines("opened"), [target.path])
    }

    func testThePreviousAppIsKeptWhenTheNewOneDoesNotOpen() throws {
        try stub("open", #"echo "$1" >> "$ROOT/opened"; exit 1"#)

        XCTAssertEqual(try runSwap(), 1)

        XCTAssertEqual(try version(of: target), "new")
        XCTAssertEqual(try version(of: previous), "old")
    }

    func testThePreviousAppReturnsWhenTheNewOneCannotMoveIn() throws {
        // The move stops halfway and leaves part of the new app behind.
        try stub("mv", #"case "$1" in */staging/TailOps.app) mkdir "$2"; exit 1;; esac; exec /bin/mv "$@""#)

        XCTAssertEqual(try runSwap(), 0)

        XCTAssertEqual(try version(of: target), "old")
        XCTAssertEqual(try lines("opened"), [target.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testThePreviousAppReturnsWhenTheNewOneIsMissing() throws {
        try FileManager.default.removeItem(at: staging.appending(path: "TailOps.app"))

        XCTAssertEqual(try runSwap(), 0)

        XCTAssertEqual(try version(of: target), "old")
        XCTAssertEqual(try lines("opened"), [target.path])
    }

    func testTheOnlyCopyIsKeptWhenItCannotBePutBack() throws {
        // The first move, which sets the installed app aside, works; every later one fails.
        try stub("mv", #"[ -e "$ROOT/moved" ] && exit 1; touch "$ROOT/moved"; exec /bin/mv "$@""#)

        XCTAssertEqual(try runSwap(), 1)

        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try version(of: previous), "old")
        XCTAssertEqual(try lines("opened"), [previous.path])
    }

    func testThePreviousAppIsKeptWhenPartOfTheNewOneIsStuck() throws {
        try stub("mv", #"case "$1 $2" in */staging/TailOps.app\ *) mkdir "$2"; exit 1;; *.partial) exit 1;; esac; exec /bin/mv "$@""#)

        XCTAssertEqual(try runSwap(), 1)

        XCTAssertEqual(try version(of: previous), "old")
        XCTAssertEqual(try lines("opened"), [previous.path])
        XCTAssertTrue(try lines("update.log").contains { $0.contains("kept at \(previous.path)") })
    }

    func testAnAppThatCannotBeReplacedIsRefusedBeforeTheDownload() throws {
        XCTAssertNoThrow(try TailOpsAppUpdater.checkReplaceable(target.path))
        XCTAssertNoThrow(try TailOpsAppUpdater.checkReplaceable(applications.appending(path: "None.app").path))

        try allowChanges(false, in: applications)
        XCTAssertThrowsError(try TailOpsAppUpdater.checkReplaceable(target.path))

        try allowChanges(true, in: applications)
        try allowChanges(false, in: target)
        XCTAssertThrowsError(try TailOpsAppUpdater.checkReplaceable(target.path))
        try allowChanges(true, in: target)
    }

    private func runSwap() throws -> Int32 {
        let script = staging.appending(path: "swap.sh")
        try TailOpsAppUpdater.swapScript.write(to: script, atomically: true, encoding: .utf8)
        // The script waits for the app's process to exit, so give it one that already has.
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try app.run()
        app.waitUntilExit()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            script.path, String(app.processIdentifier), staging.appending(path: "TailOps.app").path,
            previous.path, root.appending(path: "update.log").path, target.path,
        ]
        process.environment = ["PATH": "\(root.path)/bin:/usr/bin:/bin", "ROOT": root.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func makeApp(_ url: URL, version: String) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try version.write(to: url.appending(path: "version"), atomically: true, encoding: .utf8)
    }

    private func stub(_ name: String, _ body: String) throws {
        let bin = root.appending(path: "bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let url = bin.appending(path: name)
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func allowChanges(_ allowed: Bool, in folder: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: allowed ? 0o755 : 0o555], ofItemAtPath: folder.path)
    }

    private func version(of app: URL) throws -> String {
        try String(contentsOf: app.appending(path: "version"), encoding: .utf8)
    }

    private func lines(_ name: String) throws -> [String] {
        let url = root.appending(path: name)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }
}
