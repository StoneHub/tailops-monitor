import { execFile } from "node:child_process";
import { readdir, readFile, stat, statfs } from "node:fs/promises";
import os from "node:os";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

// Thresholds for the warnings a Fleet reader acts on; raw values are always reported too.
export const DISK_WARNING_USED_RATIO = 0.9;
export const MEMORY_WARNING_AVAILABLE_RATIO = 0.1;
export const TEMPERATURE_WARNING_CELSIUS = 80;

// A service set to restart itself never reaches "failed" while it crashes over and over:
// between attempts systemd calls it "auto-restart".
const LIST_FAILING_UNITS = ["list-units", "--state=failed,auto-restart", "--no-legend", "--plain", "--no-pager"];
// Below this are system accounts, such as the login screen's.
const FIRST_PERSONAL_UID = 1000;

export function parseMeminfo(text) {
  const kilobytes = (key) => {
    const match = new RegExp(`^${key}:\\s+(\\d+)\\s+kB$`, "m").exec(text);
    return match ? Number(match[1]) * 1024 : null;
  };
  const totalBytes = kilobytes("MemTotal");
  const availableBytes = kilobytes("MemAvailable");
  return totalBytes === null || availableBytes === null ? null : { totalBytes, availableBytes };
}

export function parseOSRelease(text) {
  const match = /^PRETTY_NAME=(.*)$/m.exec(text);
  return match ? match[1].trim().replace(/^"(.*)"$/, "$1") : null;
}

export function parseFailedUnits(text) {
  return text
    .split("\n")
    .map((line) => line.trim().split(/\s+/)[0])
    .filter((unit) => unit && unit.includes("."))
    .sort();
}

async function readDisk(mount, { statFilesystem = statfs } = {}) {
  const stats = await statFilesystem(mount);
  return {
    mount,
    totalBytes: stats.blocks * stats.bsize,
    availableBytes: stats.bavail * stats.bsize,
  };
}

async function readHomeDisk({ inspect = stat, statFilesystem } = {}) {
  let home;
  try {
    home = await inspect("/home");
  } catch (error) {
    if (error.code === "ENOENT") return;
    throw error;
  }
  if (home.dev !== (await inspect("/")).dev) return readDisk("/home", { statFilesystem });
}

async function readMaximumTemperature({ listDirectory = readdir, read = readFile } = {}) {
  const zones = (await listDirectory("/sys/class/thermal")).filter((name) => name.startsWith("thermal_zone"));
  const readings = await Promise.all(zones.map(async (zone) => {
    const milliCelsius = Number.parseInt(await read(`/sys/class/thermal/${zone}/temp`, "utf8"), 10);
    return Number.isFinite(milliCelsius) ? milliCelsius / 1000 : null;
  }));
  const valid = readings.filter((value) => value !== null && value > -40 && value < 150);
  return valid.length ? Math.max(...valid) : null;
}

async function readFailedUnits({ run = execFileAsync } = {}) {
  const { stdout } = await run(
    "systemctl",
    LIST_FAILING_UNITS,
    { encoding: "utf8", timeout: 5_000, maxBuffer: 256 * 1024, windowsHide: true },
  );
  return parseFailedUnits(stdout);
}

/**
 * The failing user services of every account that has a service manager running. A manager
 * answers only its own account, so this needs root, and asks as each account in turn.
 */
async function readFailedUserUnits({
  listDirectory = readdir,
  inspect = stat,
  run = execFileAsync,
} = {}) {
  const failing = new Set();
  for (const name of await listDirectory("/run/user")) {
    const runtimeDirectory = `/run/user/${name}`;
    const { uid, gid } = await inspect(runtimeDirectory);
    if (uid < FIRST_PERSONAL_UID) continue;
    const { stdout } = await run("systemctl", ["--user", ...LIST_FAILING_UNITS], {
      encoding: "utf8",
      // The unit runs at idle priority, so a busy host can take a while to answer.
      timeout: 20_000,
      maxBuffer: 256 * 1024,
      windowsHide: true,
      uid,
      gid,
      env: { PATH: "/usr/bin:/bin", XDG_RUNTIME_DIR: runtimeDirectory },
    });
    parseFailedUnits(stdout).forEach((unit) => failing.add(unit));
  }
  return [...failing].sort();
}

// Only the pre-step can see the real /home under ProtectHome. Keep the two checks
// independent: null means a check failed, omitted homeDisk means no separate disk.
export async function collectUserUnits(options = {}) {
  const [failedUserUnits, homeDisk] = await Promise.all([
    readFailedUserUnits(options).catch(() => null),
    readHomeDisk(options).catch(() => null),
  ]);
  const report = { schemaVersion: 1, kind: "tailops.user-units", failedUserUnits };
  if (homeDisk !== undefined) report.homeDisk = homeDisk;
  return report;
}

async function readUserChecks(path, read) {
  const report = JSON.parse(await read(path, "utf8"));
  if (!Object.hasOwn(report, "failedUserUnits")) throw new TypeError("not a user-units document");
  return report;
}

function describeFailing(units) {
  const names = units.map((unit) => unit.replace(/\.service$/, ""));
  if (names.length === 1) return `${names[0]} failed`;
  if (names.length === 2) return `${names[0]} and ${names[1]} failed`;
  return `${names[0]} and ${names.length - 1} more failed`;
}

export function healthWarnings(host) {
  const warnings = [];
  for (const disk of host.disks ?? []) {
    if (disk.totalBytes > 0 && 1 - disk.availableBytes / disk.totalBytes >= DISK_WARNING_USED_RATIO) {
      warnings.push(`disk ${disk.mount} is ${Math.round((1 - disk.availableBytes / disk.totalBytes) * 100)}% full`);
    }
  }
  if (host.memory && host.memory.availableBytes / host.memory.totalBytes <= MEMORY_WARNING_AVAILABLE_RATIO) {
    warnings.push(`memory is ${Math.round((host.memory.availableBytes / host.memory.totalBytes) * 100)}% available`);
  }
  const failing = [...(host.failedUnits ?? []), ...(host.failedUserUnits ?? [])];
  if (failing.length) {
    warnings.push(describeFailing(failing));
  }
  // Only happens when a check was asked for and could not run, so "Healthy" would be a guess.
  if (host.probeErrors?.includes("systemd-user-units")) {
    warnings.push("user services were not checked");
  }
  if (host.probeErrors?.includes("home-disk")) {
    warnings.push("disk /home was not checked");
  }
  if (host.temperatureCelsius !== null && host.temperatureCelsius >= TEMPERATURE_WARNING_CELSIUS) {
    warnings.push(`hottest sensor at ${Math.round(host.temperatureCelsius)} °C`);
  }
  return warnings;
}

/**
 * Read-only health of the collector node itself. Every probe is independent: a probe
 * that fails reports null and a probe error instead of failing the snapshot.
 */
export async function collectHostHealth({
  read = readFile,
  listDirectory = readdir,
  inspect = stat,
  statFilesystem = statfs,
  run = execFileAsync,
  system = os,
  userUnitsPath = null,
} = {}) {
  const probeErrors = [];
  const probe = async (name, action) => {
    try {
      return await action();
    } catch {
      probeErrors.push(name);
      return null;
    }
  };

  const checks = userUnitsPath ? readUserChecks(userUnitsPath, read) : null;
  const [osName, memory, rootDisk, homeDisk, failedUnits, failedUserUnits, temperatureCelsius] = await Promise.all([
    probe("os-release", async () => parseOSRelease(await read("/etc/os-release", "utf8"))),
    probe("meminfo", async () => parseMeminfo(await read("/proc/meminfo", "utf8"))),
    probe("disk", () => readDisk("/", { statFilesystem })),
    probe("home-disk", async () => {
      if (!checks) return readHomeDisk({ inspect, statFilesystem });
      const { homeDisk } = await checks;
      if (homeDisk === undefined) return null; // Shared disk or an older file.
      const { mount, totalBytes, availableBytes } = homeDisk ?? {};
      if (mount !== "/home" || !Number.isSafeInteger(totalBytes) || totalBytes <= 0
        || !Number.isSafeInteger(availableBytes) || availableBytes < 0 || availableBytes > totalBytes) {
        throw new TypeError("invalid /home reading");
      }
      return { mount, totalBytes, availableBytes };
    }),
    probe("systemd-failed-units", async () => readFailedUnits({ run })),
    probe("systemd-user-units", async () => {
      if (!checks) return null;
      const { failedUserUnits } = await checks;
      if (!Array.isArray(failedUserUnits) || failedUserUnits.some((name) => typeof name !== "string")) {
        throw new TypeError("invalid user services");
      }
      return failedUserUnits;
    }),
    probe("thermal", async () => readMaximumTemperature({ listDirectory, read })),
  ]);

  const host = {
    hostname: system.hostname(),
    os: osName,
    kernel: system.release(),
    architecture: system.arch(),
    cpuCount: system.cpus().length,
    uptimeSeconds: Math.round(system.uptime()),
    loadAverage: system.loadavg().map((value) => Math.round(value * 100) / 100),
    memory,
    disks: [rootDisk, homeDisk].filter(Boolean),
    failedUnits,
    // null means nobody asked; see `--user-units`.
    failedUserUnits,
    temperatureCelsius: temperatureCelsius === null ? null : Math.round(temperatureCelsius * 10) / 10,
    probeErrors: probeErrors.sort(),
  };
  return { ...host, warnings: healthWarnings(host) };
}
