import Foundation
import TailOpsCore

/// One row in the Phones list.
struct AndroidPhone: Identifiable, Equatable, Sendable {
    enum Transport: Equatable, Sendable {
        case wifi, tailscale, usb

        var label: String {
            switch self {
            case .wifi: return "Wi-Fi"
            case .tailscale: return "Tailscale"
            case .usb: return "USB"
            }
        }
    }

    enum State: Equatable, Sendable {
        case connected, connecting, disconnecting, available, unauthorized, offline
    }

    /// Whether the TailOps phone app may switch wireless debugging. Android lets only adb allow it.
    enum Controls: Equatable, Sendable {
        case unknown, noApp, notAllowed, allowing, allowed, failed
    }

    /// Who answered a shell command on a connection.
    struct Identity: Equatable, Sendable {
        let displayName: String
        let model: String
        let hardwareSerial: String?
    }

    let id: String
    var displayName: String
    var model: String?
    var transport: Transport
    var state: State
    var adbSerial: String?
    var transportID: String?
    var wirelessSerials: [String]
    var wirelessTransportIDs: [String: String?]
    var endpoint: String?
    var mdnsServiceName: String?
    var tailnetIP: String?
    var tailnetName: String?
    var hardwareSerial: String?
    var isKnown: Bool
    var autoConnect: Bool
    var errorMessage: String?
    var controls = Controls.unknown

    /// The same for every row of one physical phone, once it has said who it is.
    var physicalID: String { hardwareSerial ?? id }
    var isConnected: Bool { state == .connected || state == .disconnecting }
    var isBusy: Bool { state == .connecting || state == .disconnecting }
    var canDisconnect: Bool { isConnected && !wirelessSerials.isEmpty }
    var canStar: Bool {
        (transport != .usb || !wirelessSerials.isEmpty)
            && (hardwareSerial != nil || mdnsServiceName != nil || tailnetIP != nil)
    }

    var detail: String {
        var parts: [String] = []
        if let model, !model.isEmpty, model.caseInsensitiveCompare(displayName) != .orderedSame {
            parts.append(model)
        }
        parts.append(transport.label)
        if let address = endpoint ?? tailnetIP ?? (transport == .usb ? adbSerial : nil), !address.isEmpty {
            parts.append(address)
        }
        if state == .unauthorized { parts.append("Unauthorized") }
        if state == .offline { parts.append("Offline") }
        return parts.joined(separator: " · ")
    }
}

// MARK: Which records are the same phone

extension AndroidPhone {
    /// Whether an attached serial belongs to the phone that was just paired.
    static func matchesPairedDevice(_ serial: String, host: String, guid: String?) -> Bool {
        if let guid, !guid.isEmpty, serial.hasPrefix(guid), serial.contains("._adb-tls-connect._tcp") {
            return true
        }
        guard let port = serial.lastIndex(of: ":") else { return false }
        let address = serial[..<port].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return address == host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    static func mergeServices(bonjour: [ADB.Service], adb: [ADB.Service]) -> [ADB.Service] {
        var result: [ADB.Service] = []
        for service in bonjour + adb where !result.contains(service) { result.append(service) }
        return result
    }

    /// Saves one sighting of a phone, joining every saved record that is certainly the same phone.
    /// `star` is nil when the sighting says nothing about auto-connect; an existing star is kept.
    static func merging(_ seen: KnownAndroidPhone, star: Bool?, into saved: [KnownAndroidPhone]) -> [KnownAndroidPhone] {
        let matches = saved.indices.filter { index in
            let existing = saved[index]
            guard !conflicts(existing, hardware: seen.hardwareSerial, serviceName: seen.mdnsServiceName, tailnetIP: seen.tailnetIP) else {
                return false
            }
            return existing.id == seen.id
                || (seen.hardwareSerial != nil && (existing.hardwareSerial == seen.hardwareSerial || existing.id == seen.hardwareSerial))
                || (seen.mdnsServiceName != nil && existing.mdnsServiceName == seen.mdnsServiceName)
                || (seen.tailnetIP != nil && existing.tailnetIP == seen.tailnetIP)
        }
        var merged = seen
        let old = matches.map { saved[$0] }
        func keep(_ value: String?, _ field: (KnownAndroidPhone) -> String?) -> String? {
            value.flatMap { $0.isEmpty ? nil : $0 } ?? old.compactMap(field).first
        }
        merged.hardwareSerial = keep(seen.hardwareSerial, \.hardwareSerial)
        merged.model = keep(seen.model, \.model)
        merged.mdnsServiceName = keep(seen.mdnsServiceName, \.mdnsServiceName)
        merged.tailnetIP = keep(seen.tailnetIP, \.tailnetIP)
        merged.tailnetName = keep(seen.tailnetName, \.tailnetName)
        merged.lastEndpoint = keep(seen.lastEndpoint, \.lastEndpoint)
        merged.lastConnectedAt = seen.lastConnectedAt ?? old.compactMap(\.lastConnectedAt).max()
        merged.autoConnect = star ?? old.contains(where: \.autoConnect)

        guard let first = matches.first else {
            merged.id = seen.hardwareSerial ?? seen.id
            return saved + [merged]
        }
        // A record that began as an address or a Bonjour name takes the serial once it is known.
        func isTemporary(_ id: String) -> Bool { id.contains(":") || id.hasPrefix("adb-") }
        merged.id = old[0].id
        if isTemporary(merged.id), let serial = merged.hardwareSerial {
            merged.id = serial
        } else if let stable = old.first(where: { !isTemporary($0.id) }) {
            merged.id = stable.id
        }
        if merged.displayName.isEmpty { merged.displayName = old[0].displayName }
        var result = saved
        result[first] = merged
        for index in matches.dropFirst().reversed() { result.remove(at: index) }
        return result
    }

    static func conflicts(_ known: KnownAndroidPhone, hardware: String?, serviceName: String?, tailnetIP: String?) -> Bool {
        if let hardware, let existingSerial = known.hardwareSerial, hardware != existingSerial {
            return true
        }
        if let tailnetIP, let existingIP = known.tailnetIP, tailnetIP != existingIP {
            return true
        }
        if let serviceName, let existingMdns = known.mdnsServiceName, serviceName != existingMdns {
            // The end of a Bonjour name changes over time; that is fine when the serials agree.
            if let hardware, let existingSerial = known.hardwareSerial, hardware == existingSerial {
                return false
            }
            return true
        }
        return false
    }

    /// Puts what ADB lists, what the network advertises, the owner's Tailscale phones and the saved
    /// phones into one sorted list with one wireless row per phone.
    static func reconcile(
        rows: [ADB.Row],
        services: [ADB.Service],
        tailnetPeers: [TailnetPhone],
        known saved: [KnownAndroidPhone],
        verified identities: [String: Identity],
        busy: [String: State],
        errors: [String: String]
    ) -> [AndroidPhone] {
        let connectServices = services.filter { $0.type == ADB.connectServiceType }
        var list: [AndroidPhone] = []

        func savedPhone(hardware: String?, serviceName: String?, tailnetIP: String?) -> KnownAndroidPhone? {
            if let hardware, let match = saved.first(where: {
                ($0.hardwareSerial == hardware || $0.id == hardware)
                    && !conflicts($0, hardware: hardware, serviceName: serviceName, tailnetIP: tailnetIP)
            }) {
                return match
            }
            if let serviceName, let match = saved.first(where: {
                $0.mdnsServiceName == serviceName
                    && !conflicts($0, hardware: hardware, serviceName: serviceName, tailnetIP: tailnetIP)
            }) {
                return match
            }
            if let tailnetIP, let match = saved.first(where: {
                $0.tailnetIP == tailnetIP
                    && !conflicts($0, hardware: hardware, serviceName: serviceName, tailnetIP: tailnetIP)
            }) {
                return match
            }
            return nil
        }

        // 1. Devices ADB lists already, without emulators.
        // A phone on USB keeps its own row, so its wireless row can still be connected and starred.
        for row in rows where !ADB.isEmulator(row.serial) {
            let network = ADB.isNetwork(row.serial)
            let serviceName = ADB.serviceName(ofSerial: row.serial)
            let verified = identities[row.serial]
            let matchedService = network ? (
                serviceName.flatMap { name in connectServices.first { $0.name == name } }
                    ?? connectServices.first { service in
                        guard service.endpoint == row.serial else { return false }
                        if let verifiedSerial = verified?.hardwareSerial,
                           let serviceSerial = ADB.hardwareSerial(ofService: service.name),
                           verifiedSerial != serviceSerial {
                            return false
                        }
                        return true
                    }
            ) : nil
            let endpoint = network ? (matchedService?.endpoint ?? (row.serial.contains(":") ? row.serial : nil)) : nil
            let endpointHost = endpoint.flatMap(ADB.host(ofEndpoint:))
            let hardware = verified?.hardwareSerial
                ?? serviceName.flatMap(ADB.hardwareSerial(ofService:))
                ?? matchedService.flatMap { ADB.hardwareSerial(ofService: $0.name) }
                ?? (!network ? row.serial : nil)

            let peerByIP = endpointHost.flatMap { h in tailnetPeers.first { $0.address == h } }
            let known = savedPhone(
                hardware: hardware,
                serviceName: network ? (serviceName ?? matchedService?.name) : nil,
                tailnetIP: peerByIP?.address
            )
            // A saved Tailscale address counts only while that phone is online.
            let eligiblePeer = peerByIP ?? (network ? known?.tailnetIP.flatMap { ip in
                tailnetPeers.first { $0.address == ip }
            } : nil)

            let transport: Transport
            if !network {
                transport = .usb
            } else if peerByIP != nil || (endpointHost != nil && endpointHost == eligiblePeer?.address) {
                transport = .tailscale
            } else {
                transport = .wifi
            }

            let baseState: State
            switch row.state {
            case "device":
                baseState = verified != nil ? .connected : .available
            case "unauthorized", "authorizing":
                baseState = .unauthorized
            default:
                baseState = .offline
            }

            let stableID: String
            if !network {
                stableID = "usb:\(row.serial)"
            } else {
                stableID = known?.id ?? hardware ?? serviceName ?? peerByIP.map { "tailnet:\($0.address)" } ?? row.serial
            }
            let displayName = verified?.displayName
                ?? known?.displayName
                ?? eligiblePeer?.name
                ?? row.model
                ?? serviceName
                ?? row.serial
            let model = verified?.model ?? known?.model ?? row.model

            let resolvedState = busy[stableID] ?? baseState
            let item = AndroidPhone(
                id: stableID,
                displayName: displayName,
                model: model,
                transport: transport,
                state: resolvedState,
                adbSerial: row.serial,
                transportID: row.transportID,
                wirelessSerials: network ? [row.serial] : [],
                wirelessTransportIDs: network ? [row.serial: row.transportID] : [:],
                endpoint: endpoint,
                mdnsServiceName: network ? (serviceName ?? matchedService?.name ?? known?.mdnsServiceName) : nil,
                tailnetIP: eligiblePeer?.address,
                tailnetName: eligiblePeer?.name,
                hardwareSerial: hardware ?? known?.hardwareSerial,
                isKnown: known != nil || eligiblePeer != nil || verified != nil,
                autoConnect: network ? (known?.autoConnect ?? false) : false,
                errorMessage: errors[stableID]
            )
            // ADB can list one phone twice, by its Bonjour name and by address.
            if let existingIdx = list.firstIndex(where: { $0.id == item.id }) {
                var merged = list[existingIdx]
                if !merged.isConnected && item.isConnected {
                    let priorWireless = merged.wirelessSerials
                    let priorTransportIDs = merged.wirelessTransportIDs
                    merged = item
                    for serial in priorWireless where !merged.wirelessSerials.contains(serial) {
                        merged.wirelessSerials.append(serial)
                    }
                    for (serial, tid) in priorTransportIDs where merged.wirelessTransportIDs[serial] == nil {
                        merged.wirelessTransportIDs[serial] = tid
                    }
                } else {
                    for serial in item.wirelessSerials where !merged.wirelessSerials.contains(serial) {
                        merged.wirelessSerials.append(serial)
                    }
                    for (serial, tid) in item.wirelessTransportIDs {
                        merged.wirelessTransportIDs[serial] = tid
                    }
                    if merged.endpoint == nil { merged.endpoint = item.endpoint }
                    if merged.mdnsServiceName == nil { merged.mdnsServiceName = item.mdnsServiceName }
                    if merged.tailnetIP == nil { merged.tailnetIP = item.tailnetIP }
                    if merged.tailnetName == nil { merged.tailnetName = item.tailnetName }
                }
                list[existingIdx] = merged
            } else {
                list.append(item)
            }
        }

        // 2. Phones advertising wireless debugging that are not attached wirelessly yet.
        var seenMdns = Set<String>()
        for service in connectServices {
            guard seenMdns.insert(service.name).inserted else { continue }
            let hardware = ADB.hardwareSerial(ofService: service.name)
            if let idx = list.firstIndex(where: { existing in
                guard existing.transport != .usb else { return false }
                if existing.mdnsServiceName == service.name { return true }
                if let hardware, existing.hardwareSerial == hardware { return true }
                if existing.endpoint == service.endpoint {
                    if let hardware, let existingSerial = existing.hardwareSerial, hardware != existingSerial {
                        return false
                    }
                    return true
                }
                return false
            }) {
                // A connected row keeps the endpoint it is using, such as a Tailscale one.
                if !list[idx].isConnected || list[idx].endpoint == nil {
                    list[idx].endpoint = service.endpoint
                }
                if list[idx].mdnsServiceName == nil { list[idx].mdnsServiceName = service.name }
                if list[idx].state == .offline && busy[list[idx].id] == nil {
                    list[idx].state = .available
                }
                continue
            }
            let known = savedPhone(
                hardware: hardware,
                serviceName: service.name,
                tailnetIP: nil
            )
            let eligiblePeer = known?.tailnetIP.flatMap { ip in
                tailnetPeers.first { $0.address == ip }
            }
            let stableID = known?.id ?? hardware ?? service.name
            let displayName = known?.displayName ?? eligiblePeer?.name ?? service.name
            let resolvedState = busy[stableID] ?? .available
            list.append(AndroidPhone(
                id: stableID,
                displayName: displayName,
                model: known?.model,
                transport: .wifi,
                state: resolvedState,
                adbSerial: nil,
                transportID: nil,
                wirelessSerials: [],
                wirelessTransportIDs: [:],
                endpoint: service.endpoint,
                mdnsServiceName: service.name,
                tailnetIP: eligiblePeer?.address,
                tailnetName: eligiblePeer?.name,
                hardwareSerial: hardware ?? known?.hardwareSerial,
                isKnown: known != nil || eligiblePeer != nil,
                autoConnect: known?.autoConnect ?? false,
                errorMessage: errors[stableID]
            ))
        }

        // 3. The owner's online Tailscale phones that are not listed yet.
        for peer in tailnetPeers {
            let known = savedPhone(
                hardware: nil,
                serviceName: nil,
                tailnetIP: peer.address
            )
            if let idx = list.firstIndex(where: { existing in
                guard existing.transport != .usb else { return false }
                return existing.tailnetIP == peer.address || (known != nil && existing.id == known!.id)
            }) {
                if list[idx].tailnetIP == nil { list[idx].tailnetIP = peer.address }
                if list[idx].tailnetName == nil { list[idx].tailnetName = peer.name }
                if list[idx].state == .offline && busy[list[idx].id] == nil {
                    list[idx].state = .available
                }
                continue
            }
            let stableID = known?.id ?? "tailnet:\(peer.address)"
            let resolvedState = busy[stableID] ?? .available
            list.append(AndroidPhone(
                id: stableID,
                displayName: known?.displayName ?? peer.name,
                model: known?.model,
                transport: .tailscale,
                state: resolvedState,
                adbSerial: nil,
                transportID: nil,
                wirelessSerials: [],
                wirelessTransportIDs: [:],
                endpoint: nil,
                mdnsServiceName: known?.mdnsServiceName,
                tailnetIP: peer.address,
                tailnetName: peer.name,
                hardwareSerial: known?.hardwareSerial,
                isKnown: true,
                autoConnect: known?.autoConnect ?? false,
                errorMessage: errors[stableID]
            ))
        }

        return list.sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected }
            if lhs.autoConnect != rhs.autoConnect { return lhs.autoConnect }
            if lhs.isKnown != rhs.isKnown { return lhs.isKnown }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }
}

/// The TailOps app on the phone, in its released and its development build.
enum TailOpsPhoneApp {
    static let package = "dev.tailops.companion"
    static let permission = "android.permission.WRITE_SECURE_SETTINGS"

    /// Both builds can be installed side by side. `pm list packages` also matches longer names.
    static func installed(in packageList: String) -> [String] {
        let listed = packageList.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return [package, package + ".dev"].filter { listed.contains("package:" + $0) }
    }

    /// nil when this build is too old to ask for the permission; adb cannot grant it then.
    static func isAllowed(in packageDump: String) -> Bool? {
        guard packageDump.contains(permission) else { return nil }
        return packageDump.contains("\(permission): granted=true")
    }
}
