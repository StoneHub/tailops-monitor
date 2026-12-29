# TailOps Monitor

TailOps is a macOS-first Tailscale companion. The supported product is the WidgetKit extension plus its hidden Swift host app. The earlier Node browser dashboard was retired in September 2026; its last version is tagged `browser-dashboard-final` (see [ADR-0004](docs/adr/0004-retire-browser-dashboard.md)).

## Support boundary

| Area | State | Proof boundary |
| --- | --- | --- |
| Native macOS app and widget | Supported product | Signed App Group build, installed app, running process, and WidgetKit registration are separate checks |
| Linux `tailopsd` CLI | Platform project | Versioned read-only observation contract; package, host, install, runtime, and Fleet transport are separate checks |
| Taildrop Finder Service | Supported same-account transfer path | Requires the local Tailscale CLI and a reachable destination |
| Android Companion | Tailnet-only companion app (`platforms/android/`) | On-device OTP extraction, AES-256-GCM over Tailscale, Keychain/Keystore secrets, wireless debugging widget, tile and Stay connected, F-Droid release (`android-v*`) |

TailOps is the live operational client for Monroe's Fleet. The separate private Fleet repository owns durable identity, desired state, runbooks, and dated evidence. TailOps does not import that inventory or treat it as live health. See [ADR-0002](docs/adr/0002-fleet-integration.md).

## Repository layout

```text
platforms/macos/TailOpsMac/       Native app, widget, shared state, intents, and Swift tests
platforms/android/                Android companion app (`dev.tailops.companion`): OTP forwarding and wireless debugging
platforms/linux/tailopsd/         Read-only Linux Fleet observation CLI and contract tests
docs/                             Current agent guidance, architecture decisions, and history
```

## Native quick start

Requirements:

- macOS 14 or newer
- Xcode 16 or newer
- the Tailscale CLI
- an Apple Development team for signed App Group and WidgetKit testing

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
- writes snapshots, refresh health, and settings to the App Group or local fallback;
- owns Settings, Finder Services, and the Android companion receiver.

The widget shows a single status line when the last refresh failed, Tailscale is off or needs login, Tailscale reports health warnings, or an exit node is in use. Each online host shows its route (Direct, DERP region, or peer relay), and a node key expiring within seven days turns the host into a warning. Every size uses the same order: hosts that need attention, online peers, this Mac, then peers that went offline in the last seven days. Offline hosts show no action buttons, and the ones without a tile are counted in one line.

For Linux Fleet nodes that run `tailopsd`, [share the health file](docs/runbooks/linux-tailopsd.md#share-the-health-reading) on your tailnet, then list the nodes' Tailscale names in Settings → General → **Fleet health** (for example `home-server`). The host app then refreshes every 15 minutes and reads `https://<node>/fleet/host-health.json` from each one that is online. It does not log in to the node, so nothing asks for a key after the Mac sleeps. The node's tile shows a line such as "Healthy · 37 °C · disk 45%"; a failing service, a nearly full disk, low memory, or heat turns it into a warning with that reason. A node that stops answering keeps its last reading, marked stale after 45 minutes.

A host that needs attention shows why. Click the message for Host Details, or copy the whole report. If you use [T3 Code](https://t3.codes), enter one of its project folders in Settings → General → **Fix button**, and every such host also gets **Fix**: one click starts a T3 Code thread in that project with the host's report, then opens it. A second click within the hour opens the same thread, not another agent. The agent is told to look first and ask before it changes anything. That is an instruction, not a lock, so T3 Code's permission mode still decides what the agent can do. Only a click starts one: opening `tailops://fix` by itself does nothing, and Shortcuts and Siri do not offer it.

The widget is passive. It reads shared files when the host app reloads it and otherwise schedules entries only for moments its display changes: the snapshot going stale after 90 minutes or a stuck refresh timing out, with a six-hour safety reload. It supports medium, large, and extra-large families. Removing the widget leaves no separate backend process, while quitting the host app stops active refresh work.

## Actions and settings

Every host gets default actions based on its operating system:

| Device | Default actions |
| --- | --- |
| macOS | Screen Sharing (`vnc://`), Copy IP |
| Windows | Files (`smb://`), Copy IP |
| Linux, BSD, iOS, Android, and unknown OS | Copy IP |

SSH is opt-in through Settings → Host Actions (or a custom `ssh://` URL action). Custom actions come first and replace a default that opens the same URL. TailOps supports three custom action kinds:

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

## Android companion (OTP forwarding)

Open **Settings → Companion** (or `tailops://companion`) on macOS to enable the tailnet-only companion receiver (`POST /companion/v1/event`, default port `39118`) and generate a pairing QR code or link (`tailops://pair?...`).

The Android companion app (`platforms/android/`, applicationId `dev.tailops.companion`) pairs once via QR or link, wraps its pairing secret in Android Keystore, extracts verification codes locally inside `NotificationListenerService` so message bodies never leave the phone, and sends AES-256-GCM encrypted events directly over Tailscale. TailOps on macOS binds only to Tailscale addresses (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`), verifies replay protection and expiry, writes the code to the clipboard, and posts an optional code-free notification without persisting the code on disk.

On Android 15+, if the OS redacts sensitive OTP notification text, run:

```bash
adb shell appops set dev.tailops.companion RECEIVE_SENSITIVE_NOTIFICATIONS allow
```

### Wireless debugging

The companion app also controls wireless debugging on Android 11 and newer. It works without a paired Mac, and replaces the retired [Connect Android](https://github.com/StoneHub/connect-android) phone app:

- **Widget:** one tap reconnects: off, a one-second wait, on, then it shows the address once the phone accepts connections. Its power button turns wireless debugging off. When Wi-Fi returns, it checks the port again before it says **Ready to connect**. If Wi-Fi drops and returns while Android leaves the switch on, the widget is not told and can show the old address. A tap corrects it, and so does the 15-minute check when Stay connected is on.
- **Wireless ADB tile** in Quick Settings: turns wireless debugging on or off and shows the current port. If the phone is not answering, a tap reconnects it.
- **Stay connected** (off by default): brings wireless debugging back after Wi-Fi changes and after a restart. Android runs a short check about every 15 minutes while the phone is on Wi-Fi, and the app reconnects only if nothing answers. On versions that turn the switch off when Wi-Fi drops, it turns it back on when Wi-Fi returns. If you turn debugging off by hand while on Wi-Fi, it stays off until the phone restarts.
- **Keep computer approvals from expiring:** stops Android from forgetting a paired computer after 7 unused days.

Android starts its debugging service only when the wireless debugging switch changes from off to on, so a phone can say "on" and still refuse every computer until it is cycled. That is what reconnecting fixes.

Changing the switch needs a permission only adb can grant, once per install. In TailOps for Mac, connect the phone in **Settings → Phones** and press **Allow Phone Controls**. Or run this on a computer the phone is connected to, not on the phone:

```bash
adb shell pm grant dev.tailops.companion android.permission.WRITE_SECURE_SETTINGS
```

The app shows both ways, with a copy button for the command, until it is granted. The grant survives updates and is removed on uninstall. Android grants this per app, so a permission given to Connect Android does not cover TailOps. TailOps uses it only for the wireless debugging switch and the approval timeout.

If Connect Android's phone app is still installed, turn its Stay connected off and uninstall it. With Stay connected on in both apps, their checks can overlap and one can restart a connection the other just made. TailOps says so in the app when it finds both.

A debug build installs as **TailOps (test)** (`dev.tailops.companion.dev`) beside the release. Pair it separately. **Allow Phone Controls** covers whichever of the two is installed; the command needs the `.dev` name.

## Android phones

**Settings → Phones** connects Android phones to this Mac for wireless debugging. It needs `adb` from Android SDK Platform-Tools; if TailOps does not find it, the page asks where it is. The details window of an Android host has a **Phones** button too.

- **Connect** and **Disconnect** work per phone. The list holds phones on USB, phones that advertise wireless debugging on this network, and your own Android devices on Tailscale. Phones that other people share with you are left out. macOS asks once whether TailOps may find devices on the local network.
- **Show QR Code** pairs a new phone: on the phone, open Developer options → Wireless debugging → Pair device with QR code. Each phone needs this once. The code is random, lasts five minutes, and is never logged.
- **Allow Phone Controls** appears under a connected phone that has the TailOps app. It lets that app turn wireless debugging on and off (see [Wireless debugging](#wireless-debugging)). A phone app too old to ask for the permission gets no button, and Details says so.
- A **starred** phone connects by itself when the page opens, and after each tailnet refresh: at launch, on wake, when the network changes, and hourly. That pass lasts about ten seconds. A phone you disconnect by hand stays disconnected until you connect it again or TailOps restarts.
- **Details** has the log and **Choose ADB…**.

TailOps looks for phones only while the page is open and during the short pass for starred phones. A phone on Tailscale does not say which port it uses, so connecting there first tries its last address and then scans that one phone's debugging ports; the automatic pass tries only the last address. The first time the page opens with nothing attached, it restarts the ADB server once. It never does that while a device is attached.

This page replaces the retired [Connect Android](https://github.com/StoneHub/connect-android) Mac app. Phones paired there need no new pairing, but its stars do not carry over. Quit and remove that app if you still have it: when it opens with nothing attached it restarts the shared ADB server, which can interrupt a pairing in TailOps.

## Android tools for scripts and coding agents

TailOps for Mac also answers for the Android devices connected to it over ADB (Wi-Fi, USB, and emulators). It uses the `adb` already on the Mac from Android SDK Platform-Tools, and does nothing with it until asked.

```bash
/Applications/TailOps.app/Contents/MacOS/TailOps --status
```

prints one JSON object and exits without opening a window. `ready` is true when at least one device answered a shell command. Each entry in `devices` has its `serial`, ADB `state`, `transport` (`wifi`, `usb`, or `emulator`), `usable`, and either the `model` or the `reason` it cannot be used. The exit status is `0` when ready, `1` when no device is usable, and `2` when ADB could not run.

`--mcp` serves the same thing to a coding agent over stdin and stdout. The agent starts the process, and the process exits when the agent closes the pipe. Nothing listens on a port.

```bash
claude mcp add --scope user connect-android -- /Applications/TailOps.app/Contents/MacOS/TailOps --mcp
```

| Tool | What it does |
| --- | --- |
| `status` | The same report as `--status`. |
| `connect` | Reuses a device that already answers; otherwise tries paired phones that advertise on the network, starred ones first, then opens the Phones page and waits up to `timeout_seconds` (120 by default, at most 330). `open_window: false` skips the page. Accepts an `endpoint` (`host:port` from the phone's Wireless debugging screen). |
| `adb` | Runs one adb command against the device and returns its output. Refuses `kill-server`, `pair`, `disconnect`, `tcpip`, `usb`, `reconnect`, and an interactive `shell`. Name the device in `serial`; other selectors in `args` are refused. |
| `install` | Installs or updates an APK from a path on the Mac. |
| `screenshot` | Returns the screen as an image. On a phone with two displays it captures the one that is on. |

`TailOps --result-file /absolute/path.json` opens the Phones page for a script and exits. TailOps writes `pending` to that file, then `ready` with the `device` and `serial`, `failed` with a `message`, or `cancelled` when the page closes. The file is readable only by you. The page uses the ADB server that TailOps was started with, so a caller with another `ADB_SERVER_SOCKET` gets `failed`.

With one usable device, the tools need no `serial`. Every command has a time limit. The tools never restart the ADB server themselves, but when `connect` opens the Phones page with nothing attached, that page may restart it once. The tools keep the names and inputs they had in [Connect Android](https://github.com/StoneHub/connect-android), so an agent set up for it only needs the new path.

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

To try the current checkout before a release, run `scripts/release.py --install-build`. It builds and signs the tree as it is, with the version it already has, and installs that into `/Applications`. It changes no version, tag, or release, and it runs no tests.

Settings → General → **Check for Updates** asks GitHub for the newest release on demand. **Update** downloads it, requires the same signing team as the running app, refuses a quarantined download instead of clearing the flag, checks the new app's signature again, and swaps the app after it quits. If your account can't replace the app, it says so before downloading; if the swap still fails, the previous copy goes back and reopens. The previous copy is deleted only after the installed app opens, and the log says where a kept one is. The log is at `~/Library/Application Support/TailOpsMac/update.log`.

## Current follow-up work

- Add a host picker and common dashboard presets to Settings.
- Write shared state to one App Group location instead of every candidate directory, with read fallback for migration. This needs installed-widget proof.
- Decide whether sandboxed distribution justifies a signed helper or XPC path for Tailscale commands.
- Keep the Finder-based Drop Zone as wishlist work.

## Project records

- [Domain glossary](CONTEXT.md)
- [Native product decision](docs/adr/0001-native-product-boundary.md)
- [Fleet registry and live-state ownership](docs/adr/0002-fleet-integration.md)
- [Linux Fleet observation CLI](docs/adr/0003-linux-fleet-observation-cli.md)
- [Retire the browser dashboard](docs/adr/0004-retire-browser-dashboard.md)
- [Retire Wormhole and agent counts](docs/adr/0005-retire-wormhole-and-agent-counts.md)
- [April browser concept](docs/archive/2026-04/2026-04-29-tailops-monitor-design.md)
- [April implementation plan](docs/archive/2026-04/2026-04-29-tailops-monitor-implementation.md)
- [May native control-surface plan](docs/archive/2026-05/2026-05-14-tailops-macos-control-surface.md)
- [July first-run audit](docs/archive/2026-07/2026-07-03-tailops-first-run-audit.md)
- [July trust-hardening report](docs/archive/2026-07/2026-07-11-tailops-trust-hardening.html)

TailOps Monitor is available under the [MIT License](LICENSE).
