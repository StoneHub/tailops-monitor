# TailOps Monitor

TailOps is a macOS-first Tailscale companion. The supported product is the WidgetKit extension plus its hidden Swift host app. The earlier Node browser dashboard was retired in September 2026; its last version is tagged `browser-dashboard-final` (see [ADR-0004](docs/adr/0004-retire-browser-dashboard.md)).

## Support boundary

| Area | State | Proof boundary |
| --- | --- | --- |
| Native macOS app and widget | Supported product | Signed App Group build, installed app, running process, and WidgetKit registration are separate checks |
| Linux `tailopsd` CLI | Platform project | Versioned read-only observation contract; package, host, install, runtime, and Fleet transport are separate checks |
| Taildrop Finder Service | Supported same-account transfer path | Requires the local Tailscale CLI and a reachable destination |
| Magic Wormhole | Interactive cross-account transfer path | Requires the external `wormhole` CLI and both participants to be present |
| Android Companion (OTP) | Tailnet-only companion app (`platforms/android/`) | On-device OTP extraction, AES-256-GCM over Tailscale, Keychain/Keystore secrets, F-Droid release (`android-v*`) |

TailOps is the live operational client for Monroe's Fleet. The separate private Fleet repository owns durable identity, desired state, runbooks, and dated evidence. TailOps does not import that inventory or treat it as live health. See [ADR-0002](docs/adr/0002-fleet-integration.md).

## Repository layout

```text
platforms/macos/TailOpsMac/       Native app, widget, shared state, intents, and Swift tests
platforms/android/                Android companion app (`dev.tailops.companion`) for OTP forwarding
platforms/linux/tailopsd/         Read-only Linux Fleet observation CLI and contract tests
docs/                             Current agent guidance, architecture decisions, and history
```

## Native quick start

Requirements:

- macOS 14 or newer
- Xcode 16 or newer
- the Tailscale CLI
- an Apple Development team for signed App Group and WidgetKit testing
- optional Magic Wormhole CLI for cross-account file-transfer trials

Install the optional Wormhole dependency:

```bash
brew install magic-wormhole
```

Open the project:

```bash
open platforms/macos/TailOpsMac/TailOpsMac.xcodeproj
```

In Xcode, select an Apple Development team for both `TailOpsMac` and `TailOpsWidget`, then run the `TailOpsMac` scheme. The installed product is branded `TailOps.app`.

Compile without signing:

```bash
cd platforms/macos/TailOpsMac
xcodebuild -project TailOpsMac.xcodeproj -scheme TailOpsMac -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

That command proves compilation only. It does not prove that a signed App Group works, that `/Applications/TailOps.app` matches the build, or that the visible desktop widget loaded the new extension.

## Native runtime model

The hidden host app owns active work:

- runs `tailscale status --json` on launch, on an accepted refresh request, every hour while the app remains alive, and a few seconds after the Mac wakes or its network path changes (at most once a minute);
- keeps managed Fleet nodes in the shared snapshot while hiding Mullvad provider peers tagged `tag:mullvad-exit-node`;
- publishes the status snapshot first, then samples online peers with six `tailscale ping` attempts, four peers at a time, at most once per hour;
- writes snapshots, refresh health, settings, and non-secret Wormhole state to the App Group or local fallback;
- owns Settings, Finder Services, Wormhole orchestration, and the pending-transfer listener.

The widget shows a single status line when the last refresh failed, Tailscale is off or needs login, Tailscale reports health warnings, or an exit node is in use. Each online host shows its route (Direct, DERP region, or peer relay), and a node key expiring within seven days turns the host into a warning. Offline hosts show no action buttons, and hosts beyond the widget's tile budget collapse into an offline count.

For Linux Fleet nodes that run `tailopsd`, list their SSH host aliases in Settings → General → **Fleet health** (for example `fcfdev`). The host app then refreshes every 15 minutes and reads each node's health-only `/var/lib/tailopsd/host-health.json` over your existing SSH login (batch mode, strict host-key checking, fixed remote command). The node's tile shows a line such as "Healthy · 37 °C · disk 45%"; a failed unit, a nearly full disk, low memory, or heat turns it into a warning with that reason. A node that stops answering keeps its last reading, marked stale after 45 minutes.

TailOps also shows what your coding agents are doing when the Fleet agent observer is installed on a host (it records Claude Code, Codex and OpenClaw sessions from their hooks). The observer writes a counts-only `agent-summary.json`: how many agents are working, waiting, idle or stale, and which harnesses are busy. On every refresh the host app reads this Mac's copy from `~/Library/Application Support/Fleet Observer`, which is one local file read. For hosts listed in Settings → General → **Agent activity**, tapping refresh on the widget fetches `https://<host's MagicDNS name>/fleet/agent-summary.json`, which that host shares read-only on the tailnet with `tailscale serve --set-path /fleet/agent-summary.json <file>`. TailOps never logs in to those hosts and nothing runs on a schedule for them. The tile then shows a line such as "Claw · 1 working" or "2 working · 1 needs you" for 30 minutes, after which the count drops off rather than looking live. A health warning or key expiry still takes the line first.

The widget is passive. It reads shared files when the host app reloads it and otherwise schedules entries only for moments its display changes: the snapshot going stale after 90 minutes, a stuck refresh timing out, or a pending transfer expiring, with a six-hour safety reload. It supports medium, large, and extra-large families. Removing the widget leaves no separate backend process, while quitting the host app stops active refresh work.

## Actions and settings

Every host gets default actions based on its operating system:

| Device | Default actions |
| --- | --- |
| macOS | SSH, Screen Sharing (`vnc://`), Copy IP |
| Linux and BSD | SSH, Copy IP |
| Windows | Files (`smb://`), Copy IP |
| iOS and Android | Copy IP |

Custom actions come first and replace a default that opens the same URL. TailOps supports three custom action kinds:

- `ssh`: opens `ssh://host` with Terminal.
- `url`: opens an `http`, `https`, `vnc` (Screen Sharing), or `smb` (Finder) URL.
- `copy`: copies the configured value.

Settings stores host actions in `tailops-actions.json`; launch at login is read from and written to macOS through `SMAppService`. Files live in the signed App Group when available, with `Application Support/TailOpsMac` as the unsigned fallback.

Example action configuration:

```json
{
  "hostActions": [
    {
      "hostID": "openclaw",
      "actions": [
        { "emoji": "🖥", "title": "SSH", "kind": "ssh", "target": "openclaw.tailnet.ts.net" },
        { "emoji": "🧭", "title": "Dash", "kind": "url", "target": "http://openclaw.tailnet.ts.net:8080" },
        { "emoji": "📋", "title": "IP", "kind": "copy", "target": "100.64.0.2" }
      ]
    }
  ]
}
```

A sample file lives at `platforms/macos/TailOpsMac/config/tailops-actions.sample.json`.

## File transfer

Use Taildrop for same-account devices. The reachable native entry point is the Finder Service named `Send with TailOps`.

Use Magic Wormhole for interactive cross-account transfers. Pairing secrets stay in the device-local Keychain. Shared JSON contains non-secret contact and transfer metadata only. Pending notices never contain file data or a Wormhole transfer code.

The pending-notice client routes to the configured Tailnet node. The receiver listens only after a contact is paired, drops connections from outside the Tailscale address ranges (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`), and validates pairing ID, Keychain secret, HMAC, expiry, replay state, and bounded request structure. It does not tie the source address to the specific paired node.

Current Wormhole follow-up work remains in [the file-send upgrade plan](docs/superpowers/plans/2026-07-03-tailops-file-send-upgrade.html).

## Android companion (OTP forwarding)

Open **Settings → Companion** (or `tailops://companion`) on macOS to enable the tailnet-only companion receiver (`POST /companion/v1/event`, default port `39118`) and generate a pairing QR code or link (`tailops://pair?...`).

The Android companion app (`platforms/android/`, applicationId `dev.tailops.companion`) pairs once via QR or link, wraps its pairing secret in Android Keystore, extracts verification codes locally inside `NotificationListenerService` so message bodies never leave the phone, and sends AES-256-GCM encrypted events directly over Tailscale. TailOps on macOS binds only to Tailscale addresses (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`), verifies replay protection and expiry, writes the code to the clipboard, and posts an optional code-free notification without persisting the code on disk.

On Android 15+, if the OS redacts sensitive OTP notification text, run:

```bash
adb shell appops set dev.tailops.companion RECEIVE_SENSITIVE_NOTIFICATIONS allow
```

## Validation gates

Run the focused source checks with:

```bash
npm test
cd platforms/macos/TailOpsMac
swift test
swift build --target TailOpsMacViews
swift build --target TailOpsWidgetViews
```

GitHub Actions also runs unsigned Debug and Release Xcode builds. A passing source build or CI run is not installed-widget proof. Signed App Group behavior, the copied application bundle, the running executable, and the visible widget each need their own evidence.

The Linux source check runs as part of `npm test`. See [`platforms/linux/tailopsd/README.md`](platforms/linux/tailopsd/README.md) for its narrower runtime and proof boundary.

Build the architecture-neutral Linux package with `npm run pack:linux`. The optional systemd adapter runs as a restricted account with no retry policy and fixed resource limits. Follow the [Linux install runbook](docs/runbooks/linux-tailopsd.md); do not infer a successful host install from the package artifact.

## Releases and updates

TailOps releases are GitHub pre-releases signed with the owner's Apple Development identity (team `N6GPP46885`). They are not notarized, so they install only on Macs that trust that certificate. Cut one from a clean, pushed `main`:

```bash
scripts/release.py minor --notes "What changed, in a sentence or two." --install
```

The script bumps the app and widget versions and the build number, runs `npm test` and `swift test`, builds and signs a Release product without `get-task-allow`, verifies the signature, team, and version, zips `TailOps-<version>.zip` with a SHA-256 file, commits with `[skip ci]` (the gates already ran locally), tags, pushes, and publishes the pre-release. `--dry-run` stops after the zip and restores the tree. `--install` (or `--install-only v1.1.0` for an existing release) downloads the published zip, checks it against its checksum and signature, and installs it into `/Applications`.

Settings → General → **Check for Updates** asks GitHub for the newest release on demand. **Update** downloads it, requires the same signing team as the running app, refuses a quarantined download instead of clearing the flag, and swaps the app after it quits, restoring the previous copy if the new one fails its signature check. The log is at `~/Library/Application Support/TailOpsMac/update.log`.

## Current follow-up work

- Add a host picker and common dashboard presets to Settings.
- Add explicit QR setup and cancellation controls to the Wormhole flow.
- Validate Wormhole between two signed, current Mac installs.
- Fix Wormhole transfers that start near the end of a 15-minute code window: the pending notice expires with the window and the receiver derives the next window's code. Expire notices relative to creation and try `candidateCodes` on receive.
- Track the running Wormhole send/receive task so it can be cancelled, block concurrent sends, and clear a pending notice after a successful receive.
- Split `TailOpsWormholeWindowController.swift` into view, pairing editor, transfer coordinator, and a serialized pending-transfer store shared with the listener.
- Write shared state to one App Group location instead of every candidate directory, with read fallback for migration. This needs installed-widget proof.
- Decide whether sandboxed distribution justifies a signed helper or XPC path for Tailscale commands.
- Keep the Finder-based Drop Zone as wishlist work.

## Project records

- [Domain glossary](CONTEXT.md)
- [Native product decision](docs/adr/0001-native-product-boundary.md)
- [Fleet registry and live-state ownership](docs/adr/0002-fleet-integration.md)
- [Linux Fleet observation CLI](docs/adr/0003-linux-fleet-observation-cli.md)
- [Retire the browser dashboard](docs/adr/0004-retire-browser-dashboard.md)
- [April browser concept](docs/archive/2026-04/2026-04-29-tailops-monitor-design.md)
- [April implementation plan](docs/archive/2026-04/2026-04-29-tailops-monitor-implementation.md)
- [May native control-surface plan](docs/archive/2026-05/2026-05-14-tailops-macos-control-surface.md)
- [July first-run audit](docs/archive/2026-07/2026-07-03-tailops-first-run-audit.md)
- [July trust-hardening report](docs/archive/2026-07/2026-07-11-tailops-trust-hardening.html)

TailOps Monitor is available under the [MIT License](LICENSE).
