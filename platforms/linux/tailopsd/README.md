# tailopsd

`tailopsd` is a read-only Linux CLI for producing one versioned TailOps Fleet observation from the local Tailscale daemon. FCFDEV is the first install target, but the project is for Linux and contains no architecture-specific code.

The project is a collector, not a network daemon. It opens no listener, accepts no remote command, performs no SSH, and does not import the private Fleet registry. A Fleet transport adapter can invoke the CLI and attach its result to the Fleet task envelope without changing the collector.

## Requirements

- Linux
- Node.js 20 or newer
- a working local `tailscale` CLI and daemon

## Run

```bash
node bin/tailopsd.js snapshot --pretty
```

Check whether the host can run the CLI and the optional systemd timer:

```bash
node bin/tailopsd.js doctor --pretty
```

Write a snapshot atomically with mode `600`:

```bash
node bin/tailopsd.js snapshot --output /absolute/path/fleet-observation.json
```

Each snapshot also records the collector node's own read-only health under `host`: OS, kernel, uptime, load, memory, `/` and a separate `/home` filesystem if present, failing systemd units, and the hottest thermal sensor. `host.warnings` lists what needs attention: either disk at least 90% full, memory at or below 10% available, any failing unit by name, or a sensor at 80 °C or hotter. A unit counts as failing when it has failed or keeps crashing and restarting. A probe that cannot run is listed in `host.probeErrors` without failing the snapshot. Pass `--no-host` for the tailnet view alone.

Many services run under a person's account rather than the system's, and an account's service manager answers only that account. `user-units` runs as root, asks each manager in turn, and measures a separate `/home` before systemd hides it from the collector. `snapshot --user-units PATH` reads both results from that file. Without the file option, `snapshot` checks the disks directly and leaves `host.failedUserUnits` null.

```bash
sudo node bin/tailopsd.js user-units
```

`--health-output PATH` also writes a health-only document (`tailops.host-health`) with the collector, node counts, and host health but no peer list or addresses, at mode 644. The systemd unit writes it to `/var/lib/tailopsd/host-health.json`; share it on your tailnet and TailOps on a Mac shows the node's health in its widget. The [runbook](../../../docs/runbooks/linux-tailopsd.md#share-the-health-reading) has the command.

Mullvad exit nodes carrying `tag:mullvad-exit-node` are excluded by default. Include provider infrastructure only for diagnostics:

```bash
node bin/tailopsd.js snapshot --all-peers --pretty
```

## Validate

```bash
npm test
```

Build the installable package:

```bash
npm run pack:linux
```

The optional systemd adapter uses a restricted `tailopsd` account and a 15-minute oneshot timer. See the [Linux runbook](../../../docs/runbooks/linux-tailopsd.md) before installing it.

Source tests prove the CLI contract, atomic file behavior, runtime-doctor behavior, and provider-node policy. Package, host, install, runtime, schedule, and Fleet-transport proof remain separate.
