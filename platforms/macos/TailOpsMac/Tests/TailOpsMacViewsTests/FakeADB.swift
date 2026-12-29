import Foundation
import XCTest
@testable import TailOpsMacViews

/// A scripted `adb` in a throwaway folder, with its own defaults, so no test touches a phone,
/// the real ADB server, or the saved phones.
final class FakeADB {
    let folder: URL
    let defaults: UserDefaults
    private var log: URL { folder.appending(path: "calls") }
    private var environmentLog: URL { folder.appending(path: "environment") }
    var url: URL { folder.appending(path: "adb") }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "tailops-adb-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // A path keeps the file in this folder. A plain name leaves an empty one in ~/Library/Preferences.
        defaults = UserDefaults(suiteName: folder.appending(path: "defaults").path)!
        try script("exit 7")
        defaults.set(url.path, forKey: ADB.selectedPathKey)
    }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Replaces what the fake answers and forgets the earlier calls.
    func script(_ body: String) throws {
        let text = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        printf '%s:%s\\n' "$1" "$ADB_MDNS_AUTO_CONNECT" >> '\(environmentLog.path)'
        \(body)
        """
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        forgetCalls()
    }

    /// Answers by argument list: `cases` holds shell `case` branches; anything else fails.
    func answer(_ cases: String) throws {
        try script("case \"$*\" in\n\(cases)\n*) exit 7;;\nesac")
    }

    func forgetCalls() {
        try? FileManager.default.removeItem(at: log)
        try? FileManager.default.removeItem(at: environmentLog)
    }

    var calls: [String] { lines(log) }
    /// `command:ADB_MDNS_AUTO_CONNECT` for each call.
    var autoConnectSettings: [String] { lines(environmentLog) }

    func path(_ name: String) -> URL { folder.appending(path: name) }

    func write(_ text: String, to name: String) throws {
        try text.write(to: path(name), atomically: true, encoding: .utf8)
    }

    private func lines(_ url: URL) -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
}
