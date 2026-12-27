import assert from "node:assert/strict";
import test from "node:test";

import {
  collectHostHealth,
  collectUserUnits,
  healthWarnings,
  parseFailedUnits,
  parseMeminfo,
  parseOSRelease,
} from "../src/host-health.js";
import { runCLI } from "../src/cli.js";

const GiB = 1024 ** 3;

const system = {
  hostname: () => "arm-worker",
  release: () => "6.1.118",
  arch: () => "arm64",
  cpus: () => new Array(8).fill({}),
  uptime: () => 3600.4,
  loadavg: () => [0.123, 0.456, 0.789],
};

const files = {
  "/etc/os-release": 'NAME="Ubuntu"\nPRETTY_NAME="Ubuntu 24.04.5 LTS"\n',
  "/proc/meminfo": "MemTotal:       16334356 kB\nMemFree:  1000 kB\nMemAvailable:   10677896 kB\n",
  "/sys/class/thermal/thermal_zone0/temp": "37000\n",
  "/sys/class/thermal/thermal_zone1/temp": "41500\n",
};

function readers(overrides = {}) {
  return {
    system,
    read: async (path) => {
      if (!(path in files)) throw new Error(`missing ${path}`);
      return files[path];
    },
    listDirectory: async () => ["cooling_device0", "thermal_zone0", "thermal_zone1"],
    inspect: async () => ({ dev: 1 }),
    statFilesystem: async () => ({ blocks: 100, bavail: 60, bsize: GiB / 100 }),
    run: async () => ({ stdout: "" }),
    ...overrides,
  };
}

test("parsers read os-release, meminfo, and failed units", () => {
  assert.equal(parseOSRelease('PRETTY_NAME="Ubuntu 24.04.5 LTS"\n'), "Ubuntu 24.04.5 LTS");
  assert.deepEqual(parseMeminfo(files["/proc/meminfo"]), {
    totalBytes: 16334356 * 1024,
    availableBytes: 10677896 * 1024,
  });
  assert.equal(parseMeminfo("MemTotal: 1 kB\n"), null);
  assert.deepEqual(
    parseFailedUnits("rooms.service loaded failed failed Rooms\nbackup.timer loaded failed failed Backup\n\n"),
    ["backup.timer", "rooms.service"],
  );
});

test("healthy host reports raw values and no warnings", async () => {
  const host = await collectHostHealth(readers());

  assert.equal(host.hostname, "arm-worker");
  assert.equal(host.os, "Ubuntu 24.04.5 LTS");
  assert.equal(host.cpuCount, 8);
  assert.equal(host.uptimeSeconds, 3600);
  assert.deepEqual(host.loadAverage, [0.12, 0.46, 0.79]);
  assert.deepEqual(host.disks, [{ mount: "/", totalBytes: GiB, availableBytes: 0.6 * GiB }]);
  assert.deepEqual(host.failedUnits, []);
  assert.equal(host.temperatureCelsius, 41.5);
  assert.deepEqual(host.probeErrors, []);
  assert.deepEqual(host.warnings, []);
});

test("full disk, low memory, failed units, and heat become warnings", () => {
  const warnings = healthWarnings({
    disks: [{ mount: "/", totalBytes: 100, availableBytes: 5 }],
    memory: { totalBytes: 100, availableBytes: 8 },
    failedUnits: ["rooms.service"],
    temperatureCelsius: 85,
  });

  assert.deepEqual(warnings, [
    "disk / is 95% full",
    "memory is 8% available",
    "rooms failed",
    "hottest sensor at 85 °C",
  ]);
});

test("one warning names what failed, system and user services together", () => {
  const warning = (failedUnits, failedUserUnits) => healthWarnings({ failedUnits, failedUserUnits, temperatureCelsius: null });

  assert.deepEqual(warning([], []), []);
  assert.deepEqual(warning(null, null), []);
  assert.deepEqual(warning([], ["t3code.service"]), ["t3code failed"]);
  assert.deepEqual(warning(["backup.timer"], ["t3code.service"]), ["backup.timer and t3code failed"]);
  assert.deepEqual(warning(["backup.timer"], ["chat.service", "t3code.service"]), ["backup.timer and 2 more failed"]);
});

test("user services are asked for as each account, skipping system accounts", async () => {
  const owners = { "/run/user/120": 120, "/run/user/1001": 1001, "/run/user/1002": 1002 };
  const calls = [];
  const units = await collectUserUnits({
    listDirectory: async (path) => {
      assert.equal(path, "/run/user");
      return ["120", "1001", "1002"];
    },
    inspect: async (path) => ({ uid: owners[path], gid: owners[path], dev: 1 }),
    run: async (command, args, options) => {
      calls.push({ command, args, uid: options.uid, gid: options.gid, env: options.env });
      return { stdout: options.uid === 1001 ? "t3code.service loaded activating auto-restart T3 Code\n" : "" };
    },
  });

  assert.deepEqual(units, { schemaVersion: 1, kind: "tailops.user-units", failedUserUnits: ["t3code.service"] });
  assert.deepEqual(calls.map(({ uid, gid }) => [uid, gid]), [[1001, 1001], [1002, 1002]]);
  assert.equal(calls[0].command, "systemctl");
  assert.equal(calls[0].args[0], "--user");
  // A service in a crash loop is never "failed", only "auto-restart".
  assert.ok(calls[0].args.includes("--state=failed,auto-restart"));
  assert.deepEqual(calls[0].env, { PATH: "/usr/bin:/bin", XDG_RUNTIME_DIR: "/run/user/1001" });
});

function withFile(text) {
  const path = "/run/tailopsd/user-units.json";
  return readers({
    userUnitsPath: path,
    read: async (name) => {
      if (name === path && text !== null) return text;
      if (!(name in files)) throw new Error(`missing ${name}`);
      return files[name];
    },
  });
}

test("a separate /home reaches the protected snapshot and warns at 90% without rechecking /home", async () => {
  const probes = {
    listDirectory: async () => [],
    inspect: async (path) => ({ dev: path === "/" ? 1 : 2 }),
    statFilesystem: async (path) => ({ blocks: 100, bavail: path === "/home" ? 10 : 80, bsize: 4096 }),
  };
  const extra = await collectUserUnits(probes);
  const checked = [];
  const host = await collectHostHealth({
    ...withFile(JSON.stringify(extra)),
    inspect: async (path) => { checked.push(path); },
    statFilesystem: async (path) => { checked.push(path); return probes.statFilesystem(path); },
  });
  assert.deepEqual(checked, ["/"]);
  assert.deepEqual(host.disks, [
    { mount: "/", totalBytes: 409600, availableBytes: 327680 },
    { mount: "/home", totalBytes: 409600, availableBytes: 40960 },
  ]);
  assert.deepEqual(host.warnings, ["disk /home is 90% full"]);
  assert.deepEqual(host.probeErrors, []);
  const direct = await collectHostHealth(readers(probes));
  assert.deepEqual(direct.disks, host.disks);
});

test("an absent /home or one on the root filesystem is not a second disk", async () => {
  for (const missing of [false, true]) {
    const extra = await collectUserUnits({
      listDirectory: async () => [],
      inspect: async (path) => {
        if (missing && path === "/home") throw Object.assign(new Error("missing"), { code: "ENOENT" });
        return { dev: 1 };
      },
      statFilesystem: async () => { throw new Error("unexpected home probe"); },
    });
    const host = await collectHostHealth(withFile(JSON.stringify(extra)));
    assert.deepEqual(host.disks.map((disk) => disk.mount), ["/"]);
    assert.deepEqual(host.probeErrors, []);
    assert.deepEqual(host.warnings, []);
  }
});

test("failed and malformed /home probes preserve root and user services", async () => {
  const extra = await collectUserUnits({
    listDirectory: async () => [],
    inspect: async (path) => ({ dev: path === "/" ? 1 : 2 }),
    statFilesystem: async () => { throw new Error("disk unavailable"); },
  });
  for (const document of [extra, { failedUserUnits: [], homeDisk: { mount: "/home", totalBytes: "bad" } }]) {
    const host = await collectHostHealth(withFile(JSON.stringify(document)));
    assert.deepEqual(host.disks.map((disk) => disk.mount), ["/"]);
    assert.deepEqual(host.failedUserUnits, []);
    assert.deepEqual(host.probeErrors, ["home-disk"]);
    assert.deepEqual(host.warnings, ["disk /home was not checked"]);
  }
});

test("a failing user manager does not hide a separate full /home", async () => {
  const extra = await collectUserUnits({
    listDirectory: async () => ["1000"],
    inspect: async (path) => ({ uid: 1000, gid: 1000, dev: path === "/" ? 1 : 2 }),
    run: async () => { throw new Error("user manager unavailable"); },
    statFilesystem: async () => ({ blocks: 100, bavail: 0, bsize: 4096 }),
  });
  const host = await collectHostHealth(withFile(JSON.stringify(extra)));
  assert.equal(host.failedUserUnits, null);
  assert.deepEqual(host.probeErrors, ["systemd-user-units"]);
  assert.deepEqual(host.warnings, ["disk /home is 100% full", "user services were not checked"]);
});

test("user services reach the report only when asked for", async () => {

  const unasked = await collectHostHealth(readers());
  assert.equal(unasked.failedUserUnits, null);
  assert.deepEqual(unasked.probeErrors, []);

  const failing = await collectHostHealth(withFile('{"failedUserUnits":["t3code.service"]}'));
  assert.deepEqual(failing.failedUserUnits, ["t3code.service"]);
  assert.deepEqual(failing.warnings, ["t3code failed"]);
  assert.deepEqual(failing.disks.map((disk) => disk.mount), ["/"]);
  assert.deepEqual(failing.probeErrors, []);

  // Asked for but unreadable: say so, instead of looking healthy.
  for (const text of [null, "{}", "not json"]) {
    const unchecked = await collectHostHealth(withFile(text));
    assert.equal(unchecked.failedUserUnits, null);
    assert.deepEqual(unchecked.probeErrors, ["home-disk", "systemd-user-units"]);
    assert.deepEqual(unchecked.warnings, ["user services were not checked", "disk /home was not checked"]);
  }
});

test("a failing probe is reported without failing the others", async () => {
  const host = await collectHostHealth(readers({
    run: async () => { throw new Error("systemctl unavailable"); },
    listDirectory: async () => { throw new Error("no thermal"); },
  }));

  assert.equal(host.failedUnits, null);
  assert.equal(host.temperatureCelsius, null);
  assert.deepEqual(host.probeErrors, ["systemd-failed-units", "thermal"]);
  assert.equal(host.os, "Ubuntu 24.04.5 LTS");
});

test("snapshot includes host health unless --no-host is passed", async () => {
  const status = { Self: { ID: "self", HostName: "arm-worker", Online: true }, Peer: {} };
  const host = { hostname: "arm-worker", warnings: ["1 failed systemd unit"] };
  let stdout = "";
  const options = {
    collectStatus: async () => status,
    collectHost: async () => host,
    writeStdout: (value) => { stdout += value; },
    writeStderr: () => {},
  };

  assert.equal(await runCLI(["snapshot"], options), 0);
  assert.deepEqual(JSON.parse(stdout).host, host);

  stdout = "";
  assert.equal(await runCLI(["snapshot", "--no-host"], {
    ...options,
    collectHost: async () => { throw new Error("must not be called"); },
  }), 0);
  assert.equal("host" in JSON.parse(stdout), false);
});

test("--health-output writes a readable health-only document without peers", async () => {
  const status = {
    Self: { ID: "self", HostName: "fcfdev", Online: true, TailscaleIPs: ["100.64.0.1"] },
    Peer: { a: { ID: "a", HostName: "laptop", Online: false, TailscaleIPs: ["100.64.0.2"] } },
  };
  const host = { hostname: "fcfdev", warnings: [] };
  const writes = [];

  const exitCode = await runCLI(
    ["snapshot", "--output", "/var/lib/tailopsd/fleet-observation.json", "--health-output", "/var/lib/tailopsd/host-health.json"],
    {
      collectStatus: async () => status,
      collectHost: async () => host,
      now: () => new Date("2026-09-26T22:00:00.000Z"),
      writeObservation: async (path, document, options) => { writes.push({ path, document, options }); },
      writeStdout: () => {},
      writeStderr: () => {},
    },
  );

  assert.equal(exitCode, 0);
  const health = writes.find((write) => write.path.endsWith("host-health.json"));
  assert.equal(health.options.mode, 0o644);
  assert.equal(health.document.kind, "tailops.host-health");
  assert.deepEqual(health.document.host, host);
  assert.equal(health.document.summary.nodeCount, 2);
  assert.equal(JSON.stringify(health.document).includes("100.64.0"), false);
  assert.equal("nodes" in health.document, false);

  const full = writes.find((write) => write.path.endsWith("fleet-observation.json"));
  assert.equal(full.options, undefined);
});

test("--health-output refuses --no-host", async () => {
  let stderr = "";
  const exitCode = await runCLI(["snapshot", "--no-host", "--health-output", "/tmp/h.json"], {
    collectStatus: async () => ({ Self: { ID: "s" } }),
    writeStdout: () => {},
    writeStderr: (value) => { stderr += value; },
  });
  assert.equal(exitCode, 2);
  assert.match(stderr, /needs host health/);
});

test("user-units writes a readable file, or prints it", async () => {
  const units = { schemaVersion: 1, kind: "tailops.user-units", failedUserUnits: ["t3code.service"] };
  const writes = [];
  let stdout = "";
  let stderr = "";
  const options = {
    collectUnits: async () => units,
    writeObservation: async (path, document, settings) => { writes.push({ path, document, settings }); },
    writeStdout: (value) => { stdout += value; },
    writeStderr: (value) => { stderr += value; },
  };

  assert.equal(await runCLI(["user-units", "--output", "/run/tailopsd/user-units.json"], options), 0);
  assert.deepEqual(writes, [{ path: "/run/tailopsd/user-units.json", document: units, settings: { mode: 0o644 } }]);
  assert.equal(stdout, "");

  assert.equal(await runCLI(["user-units"], options), 0);
  assert.deepEqual(JSON.parse(stdout), units);

  assert.equal(await runCLI(["user-units", "--output"], options), 2);
  assert.equal(await runCLI(["user-units", "--pretty"], options), 2);
  assert.equal(stderr.trim().split("\n").length, 2);

  const refused = { ...options, collectUnits: async () => { throw new Error("EPERM"); } };
  assert.equal(await runCLI(["user-units"], refused), 3);
  const partial = { ...options, collectUnits: async () => ({ ...units, homeDisk: null }) };
  assert.equal(await runCLI(["user-units", "--output", "/run/tailopsd/user-units.json"], partial), 3);
  assert.deepEqual(writes.at(-1).document, { ...units, homeDisk: null });
});

test("snapshot passes the user-units file on to the health check", async () => {
  let received = null;
  const options = {
    collectStatus: async () => ({ Self: { ID: "self", HostName: "arm-worker", Online: true }, Peer: {} }),
    collectHost: async (settings) => { received = settings; return { hostname: "arm-worker", warnings: [] }; },
    writeStdout: () => {},
    writeStderr: () => {},
  };

  assert.equal(await runCLI(["snapshot", "--user-units", "/run/tailopsd/user-units.json"], options), 0);
  assert.deepEqual(received, { userUnitsPath: "/run/tailopsd/user-units.json" });
  assert.equal(await runCLI(["snapshot"], options), 0);
  assert.deepEqual(received, { userUnitsPath: null });
  assert.equal(await runCLI(["snapshot", "--user-units", "--pretty"], options), 2);
});
