# Changelog

## 0.4.0

- Report failing user services, not only system ones. `host.failedUserUnits` lists them, for every account with a service manager running. The systemd unit gets the list from the new `user-units` command, the one step it runs as root, and passes it on with `snapshot --user-units`. If the list is missing, the report warns that user services were not checked.
- Count a service that keeps crashing and restarting as failing. With `Restart=always` it never reaches systemd's `failed` state, so earlier versions missed it.
- Name what failed in the warning, for example `t3code failed` instead of `1 failed systemd unit`.

## 0.3.0

- Add `--health-output`, which writes a health-only document (`tailops.host-health`: collector, node counts, and host health, without the peer list or addresses) with mode 644. The systemd unit writes it to `/var/lib/tailopsd/host-health.json`, and the state directory becomes traversable (0751) so local accounts can read that one file by name. TailOps on a Mac reads it over SSH. The full observation stays mode 600.

## 0.2.1

- Run the systemd unit at idle CPU and I/O priority with a half-core runaway cap instead of a 5 percent quota. On FCFDEV the quota stretched a snapshot of an 840 KB tailnet status past the 10-second `tailscale status` timeout, so the first scheduled run failed.
- Raise the unit start timeout to 60 seconds.

## 0.2.0

- Add the collector node's own health to each observation: OS, kernel, uptime, load, memory, root disk, failed systemd units, and the hottest thermal sensor, with warnings for full disks, low memory, failed units, and heat. Each probe fails independently without failing the snapshot.
- Add `--no-host` to omit host health.

## 0.1.0

- Add the versioned Fleet observation contract.
- Exclude Mullvad provider nodes by default.
- Add runtime diagnostics and atomic snapshot output.
- Add optional restricted systemd timer packaging.
