import Foundation

public extension TailnetHost {
    /// Whether this host's Tailscale node key expires within the warning window.
    func isKeyExpiringSoon(at date: Date = Date()) -> Bool {
        guard status == .warning, let keyExpiry else { return false }
        return keyExpiry.timeIntervalSince(date) < TailnetHost.keyExpiryWarningInterval
    }

    /// Whether this host currently displays an actionable error or attention state
    /// (active health warnings, a stale health reading, an expiring node key, or a warning status).
    func hasAttentionIssue(at date: Date = Date()) -> Bool {
        if let health, !health.activeWarnings.isEmpty || health.isStale {
            return true
        }
        if isKeyExpiringSoon(at: date) {
            return true
        }
        return status == .warning
    }

    /// Human-readable attention lines for this host, ordered by priority.
    func attentionIssues(at date: Date = Date()) -> [String] {
        var issues: [String] = []
        if let health {
            if health.isStale {
                issues.append("Health reading is stale")
            } else {
                issues.append(contentsOf: health.warnings)
            }
        }
        if isKeyExpiringSoon(at: date), let keyExpiry {
            issues.append("Node key expires \(Self.formatISO8601(keyExpiry))")
        }
        if issues.isEmpty, status == .warning {
            issues.append("Host needs attention")
        }
        return issues
    }

    /// Plain-text diagnostic summary suitable for pasting directly into an agent prompt.
    func diagnosticDetailsText(at date: Date = Date()) -> String {
        var lines: [String] = []
        lines.append("TailOps host issue: \(name)")

        var statusParts: [String] = [diagnosticStatusLabel(at: date)]
        var routeDetails: [String] = []
        if let connection, connection != .idle {
            routeDetails.append(connection.label)
        }
        if status != .offline, let latest = diagnostics?.ping?.latestLatencyMilliseconds {
            routeDetails.append("\(Int(latest.rounded())) ms")
        }
        if !routeDetails.isEmpty {
            statusParts.append("(\(routeDetails.joined(separator: ", ")))")
        }
        lines.append("Status: \(statusParts.joined(separator: " "))")

        if let addressSummary = diagnosticAddressSummary {
            lines.append("Address: \(addressSummary)")
        }
        if let operatingSystem, !operatingSystem.isEmpty {
            lines.append("OS: \(operatingSystem)")
        }
        if status == .offline, let lastSeen {
            lines.append("Last seen: \(Self.formatISO8601(lastSeen))")
        }

        let issues = attentionIssues(at: date)
        if !issues.isEmpty {
            lines.append("")
            lines.append("Warnings:")
            for issue in issues {
                lines.append("- \(issue)")
            }
        }

        if let health, !health.failedUnits.isEmpty {
            lines.append("")
            lines.append("Failed systemd units:")
            for unit in health.failedUnits {
                lines.append("- \(unit)")
            }
        }

        if let health {
            lines.append("")
            let staleTag = health.isStale ? ", stale" : ""
            lines.append("Host health (observed \(Self.formatISO8601(health.observedAt))\(staleTag)):")
            if let rootDiskUsedRatio = health.rootDiskUsedRatio {
                lines.append("- Root disk: \(Int((rootDiskUsedRatio * 100).rounded()))% used")
            }
            if let memoryAvailableRatio = health.memoryAvailableRatio {
                lines.append("- Memory: \(Int((memoryAvailableRatio * 100).rounded()))% available")
            }
            if let temperatureCelsius = health.temperatureCelsius {
                lines.append("- Temperature: \(String(format: "%.1f", temperatureCelsius)) °C")
            }
            if let uptimeSeconds = health.uptimeSeconds {
                lines.append("- Uptime: \(Self.formatUptime(uptimeSeconds))")
            }
        }

        let inspectCommands = diagnosticInspectCommands()
        if !inspectCommands.isEmpty {
            lines.append("")
            lines.append("Inspect:")
            lines.append(contentsOf: inspectCommands)
        }

        return lines.joined(separator: "\n")
    }

    private func diagnosticStatusLabel(at date: Date) -> String {
        switch status {
        case .online:
            if health?.isStale == true {
                return "Stale health"
            }
            return role == .thisDevice ? "This Mac" : "Online"
        case .warning:
            if !(health?.activeWarnings.isEmpty ?? true) {
                return "Attention"
            }
            return isKeyExpiringSoon(at: date) ? "Key expiring" : "Warning"
        case .offline:
            return "Offline"
        }
    }

    private var diagnosticAddressSummary: String? {
        switch (primaryAddress, magicDNSName) {
        case (let ip?, let dns?) where ip != dns:
            return "\(ip) (\(dns))"
        case (let ip?, _):
            return ip
        case (nil, let dns?):
            return dns
        case (nil, nil):
            return nil
        }
    }

    private func diagnosticInspectCommands() -> [String] {
        guard DeviceFamily(operatingSystem: operatingSystem).offersSSH,
              let target = (magicDNSName ?? primaryAddress ?? name)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty
        else {
            return []
        }

        let quotedTarget = Self.shellSingleQuote(target)
        var commands: [String] = []

        if let health {
            if !health.failedUnits.isEmpty {
                if health.failedUnits.count == 1, let unit = health.failedUnits.first {
                    let quotedUnit = Self.shellDoubleQuotedSafeUnit(unit)
                    commands.append("ssh \(quotedTarget) 'systemctl status \(quotedUnit) --no-pager; journalctl -u \(quotedUnit) -n 50 --no-pager'")
                } else {
                    let units = health.failedUnits.map(Self.shellDoubleQuotedSafeUnit).joined(separator: " ")
                    commands.append("ssh \(quotedTarget) 'systemctl --failed --no-pager; systemctl status \(units) --no-pager'")
                }
            } else if health.warnings.contains(where: { $0.localizedCaseInsensitiveContains("failed systemd unit") }) {
                commands.append("ssh \(quotedTarget) 'systemctl --failed --no-pager'")
            }

            if health.isStale {
                commands.append("ssh \(quotedTarget) 'systemctl status tailopsd.timer tailopsd.service --no-pager'")
            }

            if health.warnings.contains(where: { $0.localizedCaseInsensitiveContains("disk ") }) {
                commands.append("ssh \(quotedTarget) 'df -h /'")
            }

            if health.warnings.contains(where: { $0.localizedCaseInsensitiveContains("memory ") }) {
                commands.append("ssh \(quotedTarget) 'free -h'")
            }
        }

        return commands
    }

    static func formatUptime(_ seconds: Int) -> String {
        let clamped = max(seconds, 0)
        let days = clamped / 86_400
        let hours = (clamped % 86_400) / 3_600
        let minutes = (clamped % 3_600) / 60
        if days > 0 {
            return "\(days)d \(hours)h"
        }
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }

    private static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    /// Quotes a string for POSIX shells only if needed, keeping readable targets clean.
    private static func shellSingleQuote(_ value: String) -> String {
        let safeCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-@:"))
        if !value.isEmpty,
           !value.hasPrefix("-"),
           value.unicodeScalars.allSatisfy({ $0.isASCII && safeCharacters.contains($0) }) {
            return value
        }
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    /// Sanitizes a systemd unit name inside a single-quoted remote command string.
    private static func shellDoubleQuotedSafeUnit(_ unit: String) -> String {
        let safeCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-@:"))
        let trimmed = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty,
           !trimmed.hasPrefix("-"),
           trimmed.unicodeScalars.allSatisfy({ $0.isASCII && safeCharacters.contains($0) }) {
            return trimmed
        }
        let escaped = trimmed
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`")
            .replacingOccurrences(of: "'", with: "'\"'\"'")
        return "\"\(escaped)\""
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
