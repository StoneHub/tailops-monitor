import AppKit
import TailOpsCore
import TailOpsShared

/// The T3 Code project where Fix starts its threads. Empty means Fix is off and no button shows.
enum FixSettings {
    static let projectFolderKey = "FixProjectFolder"

    static func projectFolder(in defaults: UserDefaults = .standard) -> String? {
        let folder = (defaults.string(forKey: projectFolderKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return folder.isEmpty ? nil : (folder as NSString).expandingTildeInPath
    }
}

/// Runs Fix: one click starts one agent thread about one host's problem, then opens it.
@MainActor
final class HostFixStarter: ObservableObject {
    static let shared = HostFixStarter()

    /// Hosts whose thread is being started right now.
    @Published private(set) var starting: Set<String> = []
    @Published private var failures: [String: Failure] = [:]

    private struct Failure {
        let problem: String
        let reason: String
    }

    private struct StartedThread {
        let problem: String
        let link: URL
        let startedAt: Date
    }

    /// A widget keeps showing a problem until the host's next health reading. Within this time a
    /// second click opens the thread it already has instead of putting two agents on one host.
    private static let reopenInterval: TimeInterval = 60 * 60

    private let threads: any AgentThreadStarting
    private let store: any TailnetStateStoring & TailOpsAppGroupRequestStoring
    private let projectFolder: @MainActor () -> String?
    private let openURL: @MainActor (URL) -> Void
    private let showDetails: @MainActor (String) -> Void
    private var startedThreads: [String: StartedThread] = [:]

    init(
        threads: any AgentThreadStarting = T3CodeCommand(),
        store: any TailnetStateStoring & TailOpsAppGroupRequestStoring = SharedSnapshotStore(),
        projectFolder: @escaping @MainActor () -> String? = { FixSettings.projectFolder() },
        openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        showDetails: @escaping @MainActor (String) -> Void = {
            TailOpsHostDetailsWindowController.shared.show(hostID: $0)
        }
    ) {
        self.threads = threads
        self.store = store
        self.projectFolder = projectFolder
        self.openURL = openURL
        self.showDetails = showDetails
    }

    var isAvailable: Bool { projectFolder() != nil }

    /// Why the last Fix for the host's current problem did not start.
    func failure(for host: TailnetHost) -> String? {
        failures[host.id].flatMap { $0.problem == Self.problem(of: host) ? $0.reason : nil }
    }

    /// Runs the click a widget saved. `tailops://fix` without a fresh one does nothing.
    func startRequestedFix() async {
        guard let request = try? store.takeFixRequest(), request.isFresh(),
              let snapshot = try? store.load(),
              let host = snapshot.hosts.first(where: { $0.id == request.hostID })
        else { return }
        await start(host)
    }

    func start(_ host: TailnetHost) async {
        let problem = Self.problem(of: host)
        if let started = startedThreads[host.id], started.problem == problem,
           Date().timeIntervalSince(started.startedAt) < Self.reopenInterval {
            openURL(started.link)
            return
        }

        guard let projectFolder = projectFolder(), starting.insert(host.id).inserted else { return }
        defer { starting.remove(host.id) }
        failures[host.id] = nil
        do {
            let title = "Fix \(host.name): \(host.attentionIssues().first ?? "check the host")"
            let link = try await threads.startThread(
                inProject: projectFolder,
                title: String(title.prefix(80)),
                message: host.fixPrompt()
            )
            startedThreads[host.id] = StartedThread(problem: problem, link: link, startedAt: Date())
            openURL(link)
        } catch {
            failures[host.id] = Failure(problem: problem, reason: error.localizedDescription)
            showDetails(host.id)
        }
    }

    /// The host's issues without their numbers, so "93% full" and "94% full" are the same problem.
    private static func problem(of host: TailnetHost) -> String {
        host.attentionIssues().joined(separator: "\n").filter { !$0.isNumber }
    }
}

protocol AgentThreadStarting: Sendable {
    /// Starts an agent on `message` and returns the link that opens its thread.
    func startThread(inProject folder: String, title: String, message: String) async throws -> URL
}

/// T3 Code's own `t3` command, which its desktop app installs in the home folder.
struct T3CodeCommand: AgentThreadStarting {
    var executableURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".t3/bin/t3")

    func startThread(inProject folder: String, title: String, message: String) async throws -> URL {
        let started: StartedThread = try await run(["thread", "start", folder, message, "--title", title, "--json"])
        // The agent is running by now, so not finding its link only means opening T3 Code without it.
        let shown: ShownThread? = try? await run(["thread", "show", started.threadId, "--messages", "0", "--json"])
        return shown?.thread.appLink ?? URL(string: "t3code://")!
    }

    private func run<Output: Decodable>(_ arguments: [String]) async throws -> Output {
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw T3CodeCommandError(message: "T3 Code is not installed on this Mac.")
        }
        let result = try await BoundedProcessRunner().run(
            executableURL: executableURL,
            arguments: arguments,
            timeout: 30,
            maximumStandardOutputBytes: 64 * 1_024,
            maximumStandardErrorBytes: 4 * 1_024
        )
        guard result.terminationStatus == 0 else {
            // T3 Code ends with the reason in plain words, such as "Start T3 Code, then retry."
            let reason = String(decoding: result.stderr, as: UTF8.self).split(whereSeparator: \.isNewline).last
            throw T3CodeCommandError(message: reason.map(String.init) ?? "T3 Code did not say why.")
        }
        return try JSONDecoder().decode(Output.self, from: result.stdout)
    }

    private struct StartedThread: Decodable {
        let threadId: String
    }

    private struct ShownThread: Decodable {
        struct Thread: Decodable {
            let link: String

            /// T3 Code prints a web link. The same path under its own scheme opens the app instead.
            var appLink: URL? {
                guard let path = URLComponents(string: link)?.percentEncodedPath,
                      path.hasPrefix("/threads/")
                else { return nil }
                return URL(string: "t3code:/" + path)
            }
        }

        let thread: Thread
    }
}

struct T3CodeCommandError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
