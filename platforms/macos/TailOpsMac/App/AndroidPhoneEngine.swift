import Foundation
import Security
import TailOpsCore
import TailOpsShared

/// Finds, connects and pairs Android phones for wireless debugging.
///
/// It works only while the Phones page is open, plus one short pass for starred phones after
/// TailOps refreshes the tailnet. Between those nothing runs.
@MainActor
final class AndroidPhoneEngine: ObservableObject {
    enum PairingPhase: Equatable {
        case idle, scanning, pairing, connecting, succeeded, failed
    }

    private enum Mode {
        case stopped, starredPass, page
    }

    private struct VerifiedPhone: Equatable {
        let identity: AndroidPhone.Identity
        let transportID: String?
    }

    static let shared = AndroidPhoneEngine()

    @Published private(set) var phones: [AndroidPhone] = []
    @Published private(set) var isPreparing = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var problem: String?
    @Published private(set) var log = ""
    @Published private(set) var pairingPhase: PairingPhase = .idle
    @Published private(set) var pairingStatus = ""
    @Published private(set) var qrPayload: String?
    private(set) var refreshCount = 0

    var connectedPhones: [AndroidPhone] { phones.filter(\.isConnected) }
    var availablePhones: [AndroidPhone] { phones.filter { !$0.isConnected } }
    var isOpen: Bool { mode == .page }
    var isIdle: Bool { mode == .stopped }

    /// Replaced in tests, which must not poll, search the network, or wait.
    var polls = true
    var searchesNetwork = true
    var pageStarWindow: TimeInterval = 4
    var starredPassWindow: TimeInterval = 10
    var starredPassInterval: TimeInterval = 60

    private let defaults: UserDefaults
    private let ownPhones: @Sendable () async -> [TailnetPhone]

    private var mode = Mode.stopped
    /// Changes whenever a run starts or ends, so late answers from the previous run are dropped.
    private var generation = UUID()
    private var adbPath = ""
    private var runTask: Task<Void, Never>?
    private var pairingTask: Task<Void, Never>?
    private var phoneTasks: [String: Task<Void, Never>] = [:]
    private var browser: ADBBonjourBrowser?
    private var hasRestartedServer = false
    private var lastStarredPass = Date.distantPast

    private var saved: [KnownAndroidPhone] = []
    private var rows: [ADB.Row] = []
    private var adbServices: [ADB.Service] = []
    private var services: [ADB.Service] = []
    private var tailnetPeers: [TailnetPhone] = []
    private var verified: [String: VerifiedPhone] = [:]
    private var busy: [String: AndroidPhone.State] = [:]
    private var errors: [String: String] = [:]
    private var loggedReasons: [String: String] = [:]

    /// Whether the TailOps phone app may switch wireless debugging, per physical phone: its USB and
    /// wireless rows share one answer. A phone in `checkedControls` is not asked again.
    private var controls: [String: AndroidPhone.Controls] = [:]
    private var checkedControls: Set<String> = []
    private var controlsTasks: [String: Task<Void, Never>] = [:]

    /// Starred phones still to connect in this run, and until when.
    private var pendingStars: Set<String> = []
    private var starDeadline = Date.distantPast
    private var triedLastAddress: Set<String> = []
    private var hasFirstInventory = false
    /// Phones disconnected by hand. Their star waits until they are connected by hand again.
    private var heldOff: Set<String> = []

    private var refreshInFlight = false
    private var queuedRefresh: Bool?
    private var refreshWaiters: [CheckedContinuation<Void, Never>] = []

    private var resultURL: URL?

    init(
        defaults: UserDefaults = .standard,
        ownPhones: @escaping @Sendable () async -> [TailnetPhone] = {
            guard let status = try? await ProcessTailscaleStatusProvider().statusJSON() else { return [] }
            return (try? TailnetSnapshotParser().ownPhones(status)) ?? []
        }
    ) {
        self.defaults = defaults
        self.ownPhones = ownPhones
    }

    // MARK: Running

    /// The Phones page is on screen.
    func open() {
        guard mode != .page else { return }
        begin(.page)
    }

    /// The Phones page is gone.
    func close() {
        guard mode == .page else { return }
        finishResult("cancelled")
        end()
    }

    /// Starts over after an ADB problem, or with another adb.
    func retry(adb url: URL? = nil) {
        if let url { defaults.set(url.path, forKey: ADB.selectedPathKey) }
        hasRestartedServer = false
        begin(.page)
    }

    func refresh() {
        guard mode == .page else { return }
        guard !adbPath.isEmpty, problem == nil else { return retry() }
        // The phone app may have been installed, removed, or allowed elsewhere meanwhile.
        checkedControls = []
        let run = generation
        Task {
            guard generation == run else { return }
            await refreshInventory(includeTailnet: true, run: run)
        }
    }

    /// Connects starred phones once, without the page. TailOps calls this after each tailnet
    /// refresh: at launch, on wake, when the network changes, and hourly.
    func connectStarredPhones() {
        let starred = KnownAndroidPhone.load(from: defaults).filter { $0.autoConnect && !heldOff.contains($0.physicalID) }
        guard !starred.isEmpty, mode != .starredPass,
              Date().timeIntervalSince(lastStarredPass) >= starredPassInterval,
              ADB.resolve(defaults: defaults) != nil
        else { return }
        lastStarredPass = Date()
        if mode == .page {
            guard hasFirstInventory else { return }
            pendingStars = Set(starred.map(\.id))
            starDeadline = Date().addingTimeInterval(starredPassWindow)
            refresh()
        } else {
            begin(.starredPass)
        }
    }

    private func begin(_ next: Mode) {
        end()
        mode = next
        let run = generation
        log = ""
        problem = nil
        isPreparing = true
        refreshCount = 0
        saved = KnownAndroidPhone.load(from: defaults)
        pendingStars = Set(saved.filter { $0.autoConnect && !heldOff.contains($0.physicalID) }.map(\.id))

        runTask = Task {
            do {
                try writeResult("pending")
                try await prepare(run: run)
                if mode == .page { try await poll(run: run) } else { try await finishStarredPass(run: run) }
            } catch is CancellationError {
                // The page closed, or another run began.
            } catch {
                guard generation == run else { return }
                problem = error.localizedDescription
                isPreparing = false
                record("Stopped: \(error.localizedDescription)")
                finishResult("failed", message: error.localizedDescription)
                if mode == .starredPass { end() }
            }
        }
    }

    private func end() {
        mode = .stopped
        generation = UUID()
        runTask?.cancel()
        runTask = nil
        cancelPairing()
        phoneTasks.values.forEach { $0.cancel() }
        phoneTasks = [:]
        controlsTasks.values.forEach { $0.cancel() }
        controlsTasks = [:]
        controls = [:]
        checkedControls = []
        browser?.stop()
        browser = nil
        isPreparing = false
        isRefreshing = false
        phones = []
        rows = []
        adbServices = []
        services = []
        tailnetPeers = []
        verified = [:]
        busy = [:]
        errors = [:]
        loggedReasons = [:]
        pendingStars = []
        starDeadline = .distantPast
        triedLastAddress = []
        hasFirstInventory = false
        refreshInFlight = false
        queuedRefresh = nil
        resumeRefreshWaiters()
    }

    private func prepare(run: UUID) async throws {
        guard let path = ADB.resolve(defaults: defaults) else {
            throw ADB.Failure(message: "ADB was not found. Install Android SDK Platform-Tools, then choose its adb executable.")
        }
        adbPath = path
        record("Using \(path)")

        // A server left by another tool may lack Local Network permission, so the page restarts it
        // once. That drops every connection: only an inventory that is empty twice allows it, and a
        // failed inventory says nothing.
        if mode == .page, !hasRestartedServer {
            var attached = ADB.deviceRows(try await adb(["devices", "-l"]))
            if attached.isEmpty { attached = ADB.deviceRows(try await adb(["devices", "-l"])) }
            guard generation == run else { return }
            if attached.isEmpty {
                record("No existing connections; restarting the ADB server once.")
                _ = try await adb(["kill-server"])
                _ = try await adb(["start-server"])
            } else {
                record("Keeping \(attached.count) existing ADB connection(s).")
            }
            hasRestartedServer = true
        }
        try Task.checkCancellation()
        startBrowsing()
        isPreparing = false

        await refreshInventory(includeTailnet: true, run: run)
        try Task.checkCancellation()
        // The window opens after one full look around, so slow discovery does not use it up.
        hasFirstInventory = true
        starDeadline = Date().addingTimeInterval(mode == .page ? pageStarWindow : starredPassWindow)
        connectPendingStars()
    }

    private func poll(run: UUID) async throws {
        guard polls else { return }
        var tick = 0
        while generation == run {
            try await Task.sleep(for: .milliseconds(2_500))
            tick += 1
            await refreshInventory(includeTailnet: tick.isMultiple(of: 4), run: run)
        }
    }

    private func finishStarredPass(run: UUID) async throws {
        while !phoneTasks.isEmpty || (!pendingStars.isEmpty && Date() < starDeadline) {
            try await Task.sleep(for: .milliseconds(min(1_000, Int(starredPassWindow * 250))))
            guard generation == run else { return }
            if !pendingStars.isEmpty { await refreshInventory(includeTailnet: false, run: run) }
        }
        guard generation == run else { return }
        end()
    }

    private func startBrowsing() {
        guard searchesNetwork, browser == nil else { return }
        let browser = ADBBonjourBrowser()
        browser.onChange = { [weak self] in
            guard let self else { return }
            services = AndroidPhone.mergeServices(bonjour: self.browser?.services ?? [], adb: adbServices)
            rebuild()
            connectPendingStars()
        }
        self.browser = browser
        browser.start()
    }

    // MARK: One phone

    func connect(_ id: String) {
        guard let phone = phones.first(where: { $0.id == id }),
              !phone.isConnected, !phone.isBusy, phone.transport != .usb, !adbPath.isEmpty
        else { return }
        heldOff.remove(phone.physicalID)
        act(on: phone, as: .connecting) { [self] run in
            do {
                try await attachWirelessly(phone, run: run)
            } catch let error where !(error is CancellationError) {
                record("Connect failed for \(phone.displayName): \(error.localizedDescription)")
                throw error
            }
        }
    }

    func disconnect(_ id: String) {
        guard let phone = phones.first(where: { $0.id == id }), phone.canDisconnect, !adbPath.isEmpty else { return }
        pendingStars.remove(id)
        heldOff.insert(phone.physicalID)
        act(on: phone, as: .disconnecting) { [self] run in
            do {
                try await detach(phone, run: run)
            } catch let error where !(error is CancellationError) {
                record("Disconnect failed for \(phone.displayName): \(error.localizedDescription)")
                throw error
            }
        }
    }

    /// Starred phones connect by themselves. Starring one does not connect it now.
    func toggleStar(_ id: String) {
        guard let phone = phones.first(where: { $0.id == id }), phone.canStar else { return }
        if phone.autoConnect { pendingStars.remove(id) }
        remember(KnownAndroidPhone(
            id: phone.id,
            displayName: phone.displayName,
            model: phone.model,
            hardwareSerial: phone.hardwareSerial,
            mdnsServiceName: phone.mdnsServiceName,
            tailnetIP: phone.tailnetIP,
            tailnetName: phone.tailnetName,
            lastEndpoint: phone.endpoint
        ), star: !phone.autoConnect)
        record("\(phone.autoConnect ? "Unstarred" : "Starred") \(phone.displayName).")
        rebuild()
    }

    private func act(
        on phone: AndroidPhone,
        as state: AndroidPhone.State,
        _ work: @escaping @MainActor (UUID) async throws -> Void
    ) {
        let run = generation
        errors[phone.id] = nil
        busy[phone.id] = state
        rebuild()
        phoneTasks[phone.id]?.cancel()
        phoneTasks[phone.id] = Task {
            var problem: String?
            do { try await work(run) } catch is CancellationError { return } catch { problem = error.localizedDescription }
            guard generation == run else { return }
            errors[phone.id] = problem
            busy[phone.id] = nil
            phoneTasks[phone.id] = nil
            rebuild()
        }
    }

    private func connectPendingStars() {
        guard mode != .stopped, hasFirstInventory, !pendingStars.isEmpty else { return }
        guard Date() <= starDeadline else {
            pendingStars = []
            return
        }
        for phone in phones where pendingStars.contains(phone.id) {
            if phone.isConnected {
                pendingStars.remove(phone.id)
                continue
            }
            guard phone.state == .available, phone.autoConnect else { continue }
            if mode == .starredPass, phone.transport == .tailscale {
                // Nobody is watching, so its ports are not scanned. Its last Tailscale address gets
                // one try, and the phone may still turn up on this Wi-Fi.
                guard !lastTailnetEndpoints(phone).isEmpty, triedLastAddress.insert(phone.id).inserted else { continue }
            } else {
                pendingStars.remove(phone.id)
            }
            record("Connecting starred phone \(phone.displayName).")
            connect(phone.id)
        }
    }

    /// Connects to `endpoint` and checks who answers. The wrong phone, or a port where nothing speaks
    /// ADB, is let go again, but only when this attempt attached it.
    private func attach(_ endpoint: String, expecting serial: String?) async throws -> VerifiedPhone? {
        try Task.checkCancellation()
        let before = try? ADB.deviceRows(await adb(["devices", "-l"], timeout: 5))
        let answer = (try? await adb(["connect", endpoint], timeout: 10)) ?? ""
        let after = (try? ADB.deviceRows(await adb(["devices", "-l"], timeout: 5))) ?? []
        let transportID = after.first { $0.serial == endpoint && $0.state == "device" }?.transportID
        let identity = try? await identity(of: endpoint, transportID: transportID)
        try Task.checkCancellation()
        if let identity {
            guard let serial, identity.hardwareSerial != serial else {
                return VerifiedPhone(identity: identity, transportID: transportID)
            }
            record("Rejected \(endpoint): another phone answered there.")
        } else if after.first(where: { $0.serial == endpoint })?.state != "offline" {
            // Such as a phone that still asks its owner to allow this Mac.
            return nil
        }
        if let before, !before.contains(where: { $0.serial == endpoint }),
           !answer.lowercased().contains("already connected") {
            _ = try? await adb(["disconnect", endpoint], timeout: 5)
        }
        return nil
    }

    private func attachWirelessly(_ phone: AndroidPhone, run: UUID) async throws {
        var tried = Set<String>()
        func attempt(_ endpoint: String, via route: String) async throws -> (String, VerifiedPhone)? {
            guard tried.insert(endpoint).inserted else { return nil }
            record("Connecting to \(phone.displayName) via \(route) (\(endpoint)).")
            return try await attach(endpoint, expecting: phone.hardwareSerial).map { (endpoint, $0) }
        }

        var found: (endpoint: String, phone: VerifiedPhone)?
        if phone.transport == .wifi, let endpoint = phone.endpoint {
            found = try await attempt(endpoint, via: "Wi-Fi")
            if found == nil, let name = phone.mdnsServiceName,
               // The phone may have moved to another port since it was listed.
               let moved = try await currentServices().first(where: { $0.type == ADB.connectServiceType && $0.name == name }) {
                found = try await attempt(moved.endpoint, via: "refreshed Wi-Fi record")
            }
        }
        if found == nil, let address = phone.tailnetIP {
            // Asked again right before probing, so a phone that left the tailnet is never scanned.
            await refreshTailnetPeers(run: run)
            guard generation == run else { return }
            if tailnetPeers.contains(where: { $0.address == address }) {
                for endpoint in lastTailnetEndpoints(phone) where found == nil {
                    found = try await attempt(endpoint, via: "last Tailscale address")
                }
                if found == nil, mode == .page {
                    record("Scanning \(phone.displayName) (\(address)) for its wireless debugging port.")
                    let ports = await ADB.openPorts(host: address, ports: ADB.debuggingPorts)
                    try Task.checkCancellation()
                    record("Found \(ports.count) open port(s) on \(phone.displayName).")
                    for port in ports where found == nil {
                        found = try await attempt("\(address):\(port)", via: "Tailscale")
                    }
                }
            }
        }
        guard let found else {
            throw ADB.Failure(message: "Could not reach wireless debugging. Check that it is on in the phone's Developer options.")
        }
        guard generation == run else { return }

        let identity = found.phone.identity
        verified[found.endpoint] = found.phone
        remember(KnownAndroidPhone(
            id: identity.hardwareSerial ?? phone.physicalID,
            displayName: identity.displayName,
            model: identity.model,
            hardwareSerial: identity.hardwareSerial ?? phone.hardwareSerial,
            mdnsServiceName: phone.mdnsServiceName,
            tailnetIP: phone.tailnetIP,
            tailnetName: phone.tailnetName,
            lastEndpoint: found.endpoint,
            lastConnectedAt: Date()
        ))
        record("Connected \(identity.displayName) (\(found.endpoint)).")
        finishResult("ready", device: identity.model, serial: found.endpoint)
        busy[phone.id] = nil
        await refreshInventory(includeTailnet: false, run: run)
    }

    private func lastTailnetEndpoints(_ phone: AndroidPhone) -> [String] {
        guard let address = phone.tailnetIP else { return [] }
        let last = saved.first { $0.id == phone.id || $0.tailnetIP == address }?.lastEndpoint
        return [phone.endpoint, last].compactMap { $0 }.filter { $0.hasPrefix("\(address):") }
    }

    private func detach(_ phone: AndroidPhone, run: UUID) async throws {
        // `host:port` may belong to another phone by now, so the transport id has to match.
        let current = (try? ADB.deviceRows(await adb(["devices", "-l"], timeout: 5))) ?? rows
        try Task.checkCancellation()
        func isStill(_ row: ADB.Row) -> Bool {
            guard let expected = phone.wirelessTransportIDs[row.serial] ?? nil else { return true }
            return row.transportID == expected
        }
        let serials = phone.wirelessSerials.filter { serial in
            guard let row = current.first(where: { $0.serial == serial }), !isStill(row) else { return true }
            record("Left \(serial) alone: another phone uses it now.")
            return false
        }

        record("Disconnecting \(phone.displayName) (\(serials.joined(separator: ", "))).")
        for serial in serials {
            _ = try? await adb(["disconnect", serial], timeout: 8)
            try Task.checkCancellation()
        }
        // ADB can keep a connection it lists by Bonjour name until its address is disconnected.
        if let endpoint = phone.endpoint, !serials.contains(endpoint),
           serials.contains(where: { ADB.serviceName(ofSerial: $0) != nil }),
           let left = try? ADB.deviceRows(await adb(["devices", "-l"], timeout: 5)),
           left.contains(where: { serials.contains($0.serial) }) {
            _ = try? await adb(["disconnect", endpoint], timeout: 8)
        }
        try Task.checkCancellation()
        guard generation == run else { return }
        serials.forEach { verified[$0] = nil }
        busy[phone.id] = nil

        await refreshInventory(includeTailnet: false, run: run)
        guard generation == run else { return }
        if rows.contains(where: { serials.contains($0.serial) && $0.state == "device" && isStill($0) }) {
            throw ADB.Failure(message: "ADB kept this connection attached.")
        }
        record("Disconnected \(phone.displayName).")
    }

    // MARK: Phone controls

    /// Lets the TailOps phone app switch wireless debugging, in every build of it on the phone.
    func allowPhoneControls(_ id: String) {
        guard let phone = phones.first(where: { $0.id == id }), phone.isConnected, !phone.isBusy,
              phone.controls == .notAllowed || phone.controls == .failed
        else { return }
        controls[phone.physicalID] = .allowing
        rebuild()
        updateControls(of: phone) { [self] in
            do {
                // Asked again, because the transport id means another phone after a server restart.
                guard let serial = phone.adbSerial,
                      try await identity(of: serial, transportID: phone.transportID).hardwareSerial == phone.hardwareSerial
                else { throw ADB.Failure(message: "Another phone answered.") }
                for (package, isAllowed) in try await phoneApps(on: phone) where !isAllowed {
                    _ = try await askShell(phone, ["pm", "grant", package, TailOpsPhoneApp.permission])
                }
                let answer = try await readControls(of: phone)
                record("Phone controls on \(phone.displayName): \(answer == .allowed ? "allowed" : "the phone did not accept the permission").")
                return answer == .notAllowed ? .failed : answer
            } catch let error where !(error is CancellationError) {
                record("Could not allow phone controls on \(phone.displayName): \(error.localizedDescription)")
                return .failed
            }
        }
    }

    /// Asks each connected phone once whether its TailOps app is there and allowed.
    private func checkControls() {
        guard mode == .page else { return }
        let connected = phones.filter(\.isConnected)
        let ids = Set(connected.map(\.physicalID))
        for (id, task) in controlsTasks where !ids.contains(id) {
            task.cancel()
            controlsTasks[id] = nil
        }
        controls = controls.filter { ids.contains($0.key) }
        checkedControls.formIntersection(ids)
        for phone in connected where !checkedControls.contains(phone.physicalID) && controlsTasks[phone.physicalID] == nil {
            updateControls(of: phone) { [self] in try? await readControls(of: phone) }
        }
    }

    /// Runs one question or change at a time per physical phone. No answer keeps the last one, and
    /// the next look around asks again.
    private func updateControls(of phone: AndroidPhone, _ work: @escaping @MainActor () async throws -> AndroidPhone.Controls?) {
        let id = phone.physicalID
        checkedControls.insert(id)
        controlsTasks[id]?.cancel()
        controlsTasks[id] = Task {
            let answer = try? await work()
            // Whoever cancelled this has already replaced or removed it.
            guard !Task.isCancelled else { return }
            controlsTasks[id] = nil
            if let answer { controls[id] = answer } else { checkedControls.remove(id) }
            rebuild()
        }
    }

    private func readControls(of phone: AndroidPhone) async throws -> AndroidPhone.Controls {
        let apps = try await phoneApps(on: phone)
        guard !apps.isEmpty else { return .noApp }
        return apps.allSatisfy(\.isAllowed) ? .allowed : .notAllowed
    }

    /// The TailOps builds on the phone that ask for the permission, and whether each has it.
    private func phoneApps(on phone: AndroidPhone) async throws -> [(package: String, isAllowed: Bool)] {
        let listed = try await askShell(phone, ["pm", "list", "packages", TailOpsPhoneApp.package])
        var apps: [(package: String, isAllowed: Bool)] = []
        for package in TailOpsPhoneApp.installed(in: listed) {
            let dump = try await askShell(phone, ["dumpsys", "package", package])
            if let isAllowed = TailOpsPhoneApp.isAllowed(in: dump) {
                apps.append((package, isAllowed))
            } else {
                let note = "\(package) on \(phone.displayName) is too old for phone controls. Update it on the phone."
                if !log.contains(note) { record(note) }
            }
        }
        return apps
    }

    private func askShell(_ phone: AndroidPhone, _ command: [String]) async throws -> String {
        guard let serial = phone.adbSerial else { throw ADB.Failure(message: "The phone is not connected.") }
        return try await adb(ADB.target(serial, transportID: phone.transportID) + ["shell"] + command, timeout: 10)
    }

    // MARK: Pairing by QR code

    func startPairing() {
        guard mode == .page, !adbPath.isEmpty, problem == nil else { return }
        cancelPairing()
        let run = generation
        pairingTask = Task {
            do {
                try await pair(run: run)
            } catch is CancellationError {
                return
            } catch {
                guard generation == run else { return }
                qrPayload = nil
                pairingPhase = .failed
                pairingStatus = error.localizedDescription
                record("QR pairing failed: \(error.localizedDescription)")
                finishResult("failed", message: error.localizedDescription)
            }
        }
    }

    func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        qrPayload = nil
        pairingPhase = .idle
        pairingStatus = ""
    }

    private func pair(run: UUID) async throws {
        // The phone advertises this random name after the scan, so only the scanned phone is paired.
        let name = "studio-" + (try Self.randomHex(count: 8))
        let password = try Self.randomHex(count: 16)
        let attachedBefore = Set(rows.filter { $0.state == "device" }.map(\.serial))
        qrPayload = "WIFI:T:ADB;S:\(name);P:\(password);;"
        pairingPhase = .scanning
        pairingStatus = "Waiting for the phone to scan…"
        record("QR code ready. Waiting up to five minutes.")

        var scanned: ADB.Service?
        let scanDeadline = Date().addingTimeInterval(300)
        while scanned == nil {
            guard Date() < scanDeadline else {
                throw ADB.Failure(message: "The QR code expired. Keep the phone on the same Wi-Fi as this Mac, then retry.")
            }
            scanned = try await currentServices().first { $0.name == name && $0.type == ADB.pairingServiceType }
            if scanned != nil { break }
            // A phone paired earlier may attach by itself meanwhile; that is what was wanted too.
            let attached = try await attachedWirelessRows().filter { !attachedBefore.contains($0.serial) }
            if attached.count == 1, let identity = try? await identity(of: attached[0].serial, transportID: attached[0].transportID) {
                guard generation == run else { return }
                adopt(attached[0], identity)
                return await finishPairing(identity, serial: attached[0].serial, run: run)
            }
            try await Task.sleep(for: .seconds(1))
        }
        guard let scanned, generation == run else { return }

        pairingPhase = .pairing
        pairingStatus = "Pairing…"
        record("The phone scanned the code; pairing.")
        let answer = try await adb(["pair", scanned.endpoint], input: password + "\n", timeout: 30)
        guard answer.contains("Successfully paired") else {
            throw ADB.Failure(message: "The phone did not confirm the pairing. Retry with a new QR code.")
        }
        guard generation == run else { return }
        qrPayload = nil
        pairingPhase = .connecting
        pairingStatus = "Connecting…"
        record("Paired. Looking for its debugging connection.")

        let guid = answer.range(of: "guid=").flatMap { range -> String? in
            let value = answer[range.upperBound...].prefix { !"] \r\n".contains($0) }
            return value.isEmpty ? nil : String(value)
        }
        let serial = guid.flatMap(ADB.hardwareSerial(ofService:))
        let connectDeadline = Date().addingTimeInterval(45)
        while Date() < connectDeadline {
            for row in try await attachedWirelessRows()
            where AndroidPhone.matchesPairedDevice(row.serial, host: scanned.host, guid: guid) {
                guard let identity = try? await identity(of: row.serial, transportID: row.transportID),
                      serial == nil || identity.hardwareSerial == serial
                else { continue }
                guard generation == run else { return }
                adopt(row, identity)
                return await finishPairing(identity, serial: row.serial, run: run)
            }
            let advertised = try await currentServices().filter { service in
                guard service.type == ADB.connectServiceType, service.endpoint != scanned.endpoint else { return false }
                return guid.map { service.name.hasPrefix($0) } ?? (service.host == scanned.host)
            }
            for service in advertised {
                let expected = serial ?? ADB.hardwareSerial(ofService: service.name)
                guard let phone = try await attach(service.endpoint, expecting: expected) else { continue }
                guard generation == run else { return }
                verified[service.endpoint] = phone
                remember(KnownAndroidPhone(
                    id: phone.identity.hardwareSerial ?? expected ?? service.name,
                    displayName: phone.identity.displayName,
                    model: phone.identity.model,
                    hardwareSerial: phone.identity.hardwareSerial ?? expected,
                    mdnsServiceName: service.name,
                    lastEndpoint: service.endpoint,
                    lastConnectedAt: Date()
                ))
                return await finishPairing(phone.identity, serial: service.endpoint, run: run)
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw ADB.Failure(message: "Paired, but the debugging connection did not answer. Check Wireless debugging on the phone and retry.")
    }

    private func finishPairing(_ identity: AndroidPhone.Identity, serial: String, run: UUID) async {
        record("Paired and connected \(identity.displayName) (\(serial)).")
        heldOff.remove(identity.hardwareSerial ?? serial)
        await refreshInventory(includeTailnet: false, run: run)
        guard generation == run else { return }
        qrPayload = nil
        pairingPhase = .succeeded
        pairingStatus = "Connected \(identity.displayName)"
        finishResult("ready", device: identity.model, serial: serial)
    }

    private func attachedWirelessRows() async throws -> [ADB.Row] {
        try Task.checkCancellation()
        let listed = (try? await adb(["devices", "-l"], timeout: 5)) ?? ""
        return ADB.deviceRows(listed).filter { $0.state == "device" && ADB.isNetwork($0.serial) }
    }

    private static func randomHex(count: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw ADB.Failure(message: "Could not make a secure pairing code.")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Looking around

    /// One look at a time. Callers that arrive meanwhile share the next one.
    private func refreshInventory(includeTailnet: Bool, run: UUID) async {
        guard generation == run, !adbPath.isEmpty else { return }
        if refreshInFlight {
            queuedRefresh = (queuedRefresh ?? false) || includeTailnet
            await withCheckedContinuation { refreshWaiters.append($0) }
            return
        }
        refreshInFlight = true
        isRefreshing = true
        var next: Bool? = includeTailnet
        while let includeTailnet = next, generation == run, !Task.isCancelled {
            await lookAround(includeTailnet: includeTailnet, run: run)
            guard generation == run else { return }
            next = queuedRefresh
            queuedRefresh = nil
        }
        guard generation == run else { return }
        refreshInFlight = false
        isRefreshing = false
        resumeRefreshWaiters()
    }

    private func resumeRefreshWaiters() {
        let waiters = refreshWaiters
        refreshWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func lookAround(includeTailnet: Bool, run: UUID) async {
        // Tailscale first, so a phone starred by its tailnet address joins its connected row.
        if includeTailnet { await refreshTailnetPeers(run: run) }
        let advertised = (try? await adb(["mdns", "services"], timeout: 3)) ?? ""
        guard generation == run else { return }
        adbServices = ADB.services(advertised)
        services = AndroidPhone.mergeServices(bonjour: browser?.services ?? [], adb: adbServices)

        if let listed = try? await adb(["devices", "-l"], timeout: 10) {
            guard generation == run else { return }
            rows = ADB.deviceRows(listed)
            // The same serial on a new transport can be another phone.
            let known = verified.count
            verified = verified.filter { serial, phone in
                rows.contains { $0.serial == serial && $0.state == "device" && $0.transportID == phone.transportID }
            }
            if verified.count != known { checkedControls = [] }
            var reasons: [String: String] = [:]
            for row in rows {
                if row.state != "device" {
                    reasons[row.serial] = ADB.unusableReason(state: row.state)
                } else if verified[row.serial] == nil, !ADB.isEmulator(row.serial) {
                    let identity = try? await identity(of: row.serial, transportID: row.transportID)
                    guard generation == run else { return }
                    if let identity {
                        adopt(row, identity)
                    } else {
                        reasons[row.serial] = ADB.unansweredReason
                    }
                }
            }
            reasons.merge(await reportUsableDevice(run: run)) { first, _ in first }
            guard generation == run else { return }
            for (serial, reason) in reasons.sorted(by: { $0.key < $1.key }) where loggedReasons[serial] != reason {
                record("\(serial) is listed but not usable: \(reason)")
            }
            loggedReasons = reasons
        }
        rebuild()
        connectPendingStars()
        checkControls()
        refreshCount += 1
    }

    private func refreshTailnetPeers(run: UUID) async {
        let peers = await ownPhones()
        guard generation == run else { return }
        tailnetPeers = peers
    }

    private func currentServices() async throws -> [ADB.Service] {
        try Task.checkCancellation()
        // macOS keeps finding phones when ADB's own discovery is unwell.
        let advertised = (try? await adb(["mdns", "services"], timeout: 3)) ?? ""
        try Task.checkCancellation()
        return AndroidPhone.mergeServices(bonjour: browser?.services ?? [], adb: ADB.services(advertised))
    }

    private func identity(of serial: String, transportID: String?) async throws -> AndroidPhone.Identity {
        let target = ADB.target(serial, transportID: transportID)
        func ask(_ command: [String], timeout: TimeInterval) async throws -> String {
            try await adb(target + command, timeout: timeout).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard try await ask(["get-state"], timeout: 5) == "device" else {
            throw ADB.Failure(message: "The phone is not ready.")
        }
        let model = try await ask(["shell", "getprop", "ro.product.model"], timeout: 5)
        guard !model.isEmpty else { throw ADB.Failure(message: "The phone did not say what it is.") }
        let name = try? await ask(["shell", "settings", "get", "global", "device_name"], timeout: 3)
        let hardwareSerial = try? await ask(["shell", "getprop", "ro.serialno"], timeout: 3)
        return AndroidPhone.Identity(
            displayName: name.flatMap(Self.deviceName) ?? model,
            model: model,
            hardwareSerial: hardwareSerial.flatMap(Self.serialNumber)
        )
    }

    private static func deviceName(_ raw: String) -> String? {
        let isMissing = raw.isEmpty || raw.lowercased() == "null" || raw.contains("\n")
            || raw.hasPrefix("Error") || raw.contains("Exception")
        return isMissing ? nil : raw
    }

    private static func serialNumber(_ raw: String) -> String? {
        raw.isEmpty || raw.contains(where: \.isWhitespace) || raw.lowercased() == "unknown" ? nil : raw
    }

    private func adb(_ arguments: [String], input: String? = nil, timeout: TimeInterval = 15) async throws -> String {
        try Task.checkCancellation()
        let output = try await ADB.run(adbPath, arguments, input: input, timeout: timeout)
        try Task.checkCancellation()
        guard output.status == 0 else {
            // Its output is left out, because pairing output can hold the password.
            throw ADB.Failure(message: "ADB \(arguments.first { !$0.hasPrefix("-") } ?? "command") failed (exit \(output.status)).")
        }
        return output.text
    }

    // MARK: Remembering

    private func adopt(_ row: ADB.Row, _ identity: AndroidPhone.Identity) {
        verified[row.serial] = VerifiedPhone(identity: identity, transportID: row.transportID)
        let isNetwork = ADB.isNetwork(row.serial)
        let name = ADB.serviceName(ofSerial: row.serial)
        let peer = ADB.host(ofEndpoint: row.serial).flatMap { host in tailnetPeers.first { $0.address == host } }
        let service = services.first { service in
            guard service.type == ADB.connectServiceType else { return false }
            if let name { return service.name == name }
            guard service.endpoint == row.serial else { return false }
            let advertised = ADB.hardwareSerial(ofService: service.name)
            return advertised == nil || identity.hardwareSerial == nil || advertised == identity.hardwareSerial
        }
        let serial = identity.hardwareSerial ?? name.flatMap(ADB.hardwareSerial(ofService:)) ?? (isNetwork ? nil : row.serial)
        remember(KnownAndroidPhone(
            id: serial ?? name ?? peer.map { "tailnet:\($0.address)" } ?? row.serial,
            displayName: identity.displayName,
            model: identity.model,
            hardwareSerial: serial,
            mdnsServiceName: name ?? service?.name,
            tailnetIP: peer?.address,
            tailnetName: peer?.name,
            lastEndpoint: isNetwork ? service?.endpoint ?? (name == nil ? row.serial : nil) : nil,
            lastConnectedAt: Date()
        ))
    }

    private func remember(_ phone: KnownAndroidPhone, star: Bool? = nil) {
        let before = Set(saved.map(\.id))
        saved = AndroidPhone.merging(phone, star: star, into: saved)
        // A pending star follows its phone when two records turn out to be the same one.
        let gone = before.subtracting(saved.map(\.id)).intersection(pendingStars)
        if !gone.isEmpty, let joined = saved.first(where: {
            $0.id == phone.id
                || (phone.hardwareSerial != nil && $0.hardwareSerial == phone.hardwareSerial)
                || (phone.tailnetIP != nil && $0.tailnetIP == phone.tailnetIP)
        }) {
            pendingStars.subtract(gone)
            pendingStars.insert(joined.id)
        }
        KnownAndroidPhone.save(saved, to: defaults)
    }

    private func rebuild() {
        phones = AndroidPhone.reconcile(
            rows: rows,
            services: services,
            tailnetPeers: tailnetPeers,
            known: saved,
            verified: verified.mapValues(\.identity),
            busy: busy,
            errors: errors
        )
        for index in phones.indices where phones[index].isConnected {
            phones[index].controls = controls[phones[index].physicalID] ?? .unknown
        }
    }

    private func record(_ message: String) {
        log += "\(Date().formatted(date: .omitted, time: .standard))  \(message)\n"
        if log.count > 32_000 { log = String(log.suffix(24_000)) }
    }

    // MARK: Telling a script or agent how it went

    private struct AutomationResult: Encodable {
        let version = 1
        let state: String
        let device: String?
        let serial: String?
        let message: String?
    }

    /// Reports the next connection to `url` as `pending`, then `ready`, `failed`, or `cancelled`.
    func report(to url: URL) {
        finishResult("cancelled")
        resultURL = url
        guard mode == .page else { return begin(.page) }
        // The first look around answers a request that comes while the page is still starting.
        do { try writeResult("pending") } catch { record(error.localizedDescription) }
        if !isPreparing { refresh() }
    }

    /// Runs the request an agent or script saved before it opened `tailops://phones`.
    func answerSavedRequest(from store: SharedSnapshotStore = SharedSnapshotStore()) {
        guard let request = try? store.takePhonesRequest(), request.isFresh(), request.resultPath.hasPrefix("/") else { return }
        report(to: URL(fileURLWithPath: request.resultPath))
        if request.adbServer != ProcessInfo.processInfo.environment["ADB_SERVER_SOCKET"] {
            finishResult("failed", message: "TailOps uses another ADB server than the one in ADB_SERVER_SOCKET.")
        }
    }

    private func finishResult(_ state: String, device: String? = nil, serial: String? = nil, message: String? = nil) {
        do {
            try writeResult(state, device: device, serial: serial, message: message)
        } catch {
            record(error.localizedDescription)
        }
        resultURL = nil
    }

    private func writeResult(_ state: String, device: String? = nil, serial: String? = nil, message: String? = nil) throws {
        guard let resultURL else { return }
        let files = FileManager.default
        let staging = resultURL.deletingLastPathComponent().appending(path: ".tailops-" + UUID().uuidString)
        do {
            // Readers only ever see a whole file, and only this user can read it.
            try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: staging) }
            let file = staging.appending(path: "result.json")
            let data = try JSONEncoder().encode(AutomationResult(state: state, device: device, serial: serial, message: message))
            guard files.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]),
                  rename(file.path, resultURL.path) == 0
            else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            throw ADB.Failure(message: "Could not write the automation result. Use a writable result path.")
        }
    }

    /// Settles a waiting result with a device that already answers; an emulator counts here.
    /// Returns why an emulator could not be used.
    private func reportUsableDevice(run: UUID) async -> [String: String] {
        guard resultURL != nil else { return [:] }
        if let ready = verified.min(by: { $0.key < $1.key }) {
            finishResult("ready", device: ready.value.identity.model, serial: ready.key)
            return [:]
        }
        var reasons: [String: String] = [:]
        for row in rows where row.state == "device" && ADB.isEmulator(row.serial) {
            let identity = try? await identity(of: row.serial, transportID: row.transportID)
            guard generation == run else { return [:] }
            if let identity {
                finishResult("ready", device: identity.model, serial: row.serial)
                break
            }
            reasons[row.serial] = ADB.unansweredReason
        }
        return reasons
    }
}
