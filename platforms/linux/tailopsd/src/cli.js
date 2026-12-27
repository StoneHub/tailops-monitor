import { createRequire } from "node:module";

import { writeObservationFile } from "./atomic-snapshot.js";
import { buildFleetObservation, buildHostHealthDocument } from "./fleet-observation.js";
import { collectHostHealth, collectUserUnits } from "./host-health.js";
import { inspectLinuxRuntime } from "./runtime-doctor.js";
import { collectTailscaleStatus } from "./tailscale-command.js";

const require = createRequire(import.meta.url);
const { version } = require("../package.json");

const HELP = `Usage:
  tailopsd snapshot [--all-peers] [--no-host] [--pretty] [--output ABSOLUTE_PATH]
                    [--health-output ABSOLUTE_PATH] [--user-units ABSOLUTE_PATH]
  tailopsd user-units [--output ABSOLUTE_PATH]
  tailopsd doctor [--pretty]
  tailopsd version

Commands:
  snapshot     Produce one read-only TailOps Fleet observation.
  user-units   Check failing user services and a separate /home disk. Needs root.
  doctor       Check the Linux CLI and optional systemd-timer requirements.
  version      Print the installed tailopsd version.

Options:
  --all-peers  Include provider nodes such as Mullvad exit nodes.
  --no-host    Omit this node's own health (disk, memory, load, failed units).
  --pretty     Pretty-print the JSON result.
  --output     Atomically write the observation to an absolute path (mode 600).
  --health-output
               Also write the health-only document, without peers or addresses (mode 644).
  --user-units Read user services and /home disk usage from the user-units file.
  -h, --help   Show this help.
`;

function writeLine(write, value) {
  write(value.endsWith("\n") ? value : `${value}\n`);
}

export async function runCLI(
  args,
  {
    collectStatus = collectTailscaleStatus,
    collectHost = collectHostHealth,
    collectUnits = collectUserUnits,
    inspectRuntime = inspectLinuxRuntime,
    writeObservation = writeObservationFile,
    now = () => new Date(),
    writeStdout = (value) => process.stdout.write(value),
    writeStderr = (value) => process.stderr.write(value),
  } = {},
) {
  if (args.includes("--help") || args.includes("-h")) {
    writeStdout(HELP);
    return 0;
  }

  if (args[0] === "version" || args[0] === "--version") {
    writeLine(writeStdout, `tailopsd ${version}`);
    return 0;
  }

  if (args[0] === "doctor") {
    const unknownDoctorOption = args.slice(1).find((argument) => argument !== "--pretty");
    if (unknownDoctorOption) {
      writeLine(writeStderr, `tailopsd: unknown option ${unknownDoctorOption}`);
      return 2;
    }

    const report = await inspectRuntime({
      collectStatus,
      observedAt: now().toISOString(),
    });
    writeLine(writeStdout, JSON.stringify(report, null, args.includes("--pretty") ? 2 : 0));
    return report.status === "ready" ? 0 : 4;
  }

  if (args[0] === "user-units") {
    const [option, unitsPath, ...extra] = args.slice(1);
    if (option !== undefined && (option !== "--output" || !unitsPath || extra.length)) {
      writeLine(writeStderr, "tailopsd: user-units takes only --output and an absolute path");
      return 2;
    }
    try {
      const units = await collectUnits();
      if (unitsPath) {
        await writeObservation(unitsPath, units, { mode: 0o644 });
      } else {
        writeLine(writeStdout, JSON.stringify(units));
      }
      // A partial file still gives the restricted snapshot the other reading.
      if (units.failedUserUnits === null || units.homeDisk === null) {
        writeLine(writeStderr, "tailopsd: user-units checks incomplete");
        return 3;
      }
      return 0;
    } catch (error) {
      writeLine(writeStderr, `tailopsd: ${error.message}`);
      return 3;
    }
  }

  if (args[0] !== "snapshot") {
    writeLine(writeStderr, "tailopsd: expected snapshot, user-units, doctor, or version");
    writeStderr(HELP);
    return 2;
  }

  let outputPath = null;
  let healthOutputPath = null;
  let userUnitsPath = null;
  const snapshotFlags = [];
  for (let index = 1; index < args.length; index += 1) {
    const argument = args[index];
    if (argument === "--output") {
      outputPath = args[index + 1] ?? null;
      if (!outputPath || outputPath.startsWith("--")) {
        writeLine(writeStderr, "tailopsd: --output requires an absolute path");
        return 2;
      }
      index += 1;
    } else if (argument === "--health-output") {
      healthOutputPath = args[index + 1] ?? null;
      if (!healthOutputPath || healthOutputPath.startsWith("--")) {
        writeLine(writeStderr, "tailopsd: --health-output requires an absolute path");
        return 2;
      }
      index += 1;
    } else if (argument === "--user-units") {
      userUnitsPath = args[index + 1] ?? null;
      if (!userUnitsPath || userUnitsPath.startsWith("--")) {
        writeLine(writeStderr, "tailopsd: --user-units requires an absolute path");
        return 2;
      }
      index += 1;
    } else if (argument === "--all-peers" || argument === "--pretty" || argument === "--no-host") {
      snapshotFlags.push(argument);
    } else {
      writeLine(writeStderr, `tailopsd: unknown option ${argument}`);
      return 2;
    }
  }

  try {
    const [status, host] = await Promise.all([
      collectStatus(),
      snapshotFlags.includes("--no-host") ? null : collectHost({ userUnitsPath }),
    ]);
    const observation = buildFleetObservation(status, {
      includeProviderNodes: snapshotFlags.includes("--all-peers"),
      observedAt: now().toISOString(),
      host,
    });

    if (healthOutputPath) {
      if (snapshotFlags.includes("--no-host")) {
        writeLine(writeStderr, "tailopsd: --health-output needs host health; drop --no-host");
        return 2;
      }
      await writeObservation(healthOutputPath, buildHostHealthDocument(observation), { mode: 0o644 });
    }

    if (outputPath) {
      await writeObservation(outputPath, observation);
      writeLine(writeStdout, JSON.stringify({
        schemaVersion: 1,
        kind: "tailops.snapshot-write",
        status: "written",
        path: outputPath,
        observedAt: observation.observedAt,
        nodeCount: observation.summary.nodeCount,
        hostWarnings: observation.host?.warnings.length ?? null,
        ...(healthOutputPath ? { healthPath: healthOutputPath } : {}),
      }));
    } else {
      const spacing = snapshotFlags.includes("--pretty") ? 2 : 0;
      writeLine(writeStdout, JSON.stringify(observation, null, spacing));
    }
    return 0;
  } catch (error) {
    writeLine(writeStderr, `tailopsd: ${error.message}`);
    return 3;
  }
}
