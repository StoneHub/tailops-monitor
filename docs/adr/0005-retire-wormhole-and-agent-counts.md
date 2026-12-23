# Retire Wormhole and agent counts

TailOps removes Magic Wormhole transfers and the per-host agent counts. Release 1.4.1 is the last one that has them.

Wormhole sent files to a paired contact on another Tailscale account. The owner did not use it. It needed both people present, a separate command-line tool, a second network listener on TCP `39117`, and a settings window of its own, and five of the nine open follow-up items were about it. Taildrop still covers the owner's own devices.

Agent counts came from the Fleet agent observer, which was itself retired on 2026-12-03, so the line had no source left. T3 Code already shows which agents are working or waiting.

The address checks that the Wormhole listener shared with the Android companion receiver live in `App/TailnetInterface.swift` now. TailOps does not delete what an earlier version saved: the `tailops-wormhole*.json` files in the App Group and the Keychain items under `dev.tailops.monitor.wormhole` stay until the owner removes them.
