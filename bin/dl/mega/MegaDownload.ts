#!/usr/bin/env bun
import { existsSync, realpathSync, statSync } from "node:fs";
import { mkdir, readdir, readFile, rm } from "node:fs/promises";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { parseArgs } from "node:util";

// ============================================================================
// Types
// ============================================================================

export type CliOptions = ReturnType<typeof parseCli>;
export type Config = ReturnType<typeof buildConfig>;

export interface ChromeTab {
  readonly id: string;
  readonly title: string;
  readonly url: string;
}

export interface Transfer {
  readonly tag: string;
  readonly name: string;
  readonly dest: string;
  readonly progress: string;
  readonly state: string;
}

export interface QuotaHit {
  readonly remaining: readonly Transfer[];
  readonly waitSec: number;
  readonly targetEpochSec: number;
  readonly resumeAt: string;
}

interface Session {
  megaStarted: boolean;
  caffeinateProc: ReturnType<typeof Bun.spawn> | null;
  totalOk: number;
  totalFail: number;
  cleaningUp: boolean;
}

// ============================================================================
// Entry Point & Top-Down Flow
// ============================================================================

async function main(): Promise<void> {
  const options = parseCli(process.argv.slice(2));
  if (options.help) return console.log(USAGE);

  const scriptDir = path.dirname(realpathSync(import.meta.path));
  const envFile = process.env.MEGA_ENV_FILE || path.join(scriptDir, ".env");
  const fileEnv = existsSync(envFile) ? parseEnvText(await readFile(envFile, "utf8")) : {};
  const config = buildConfig(scriptDir, envFile, { ...fileEnv, ...process.env });

  if (options.resetPassword && options.dryRun) {
    if (!config.smbHost) fail(`WINPC_HOST is not set. Configure ${config.envFile} first.`);
    for (const host of [config.smbHost, config.smbRemoteHost].filter(Boolean)) {
      await ensureKeychainPassword(config, host, true);
    }
    return;
  }
  if (options.moveOnly) return runMoveStep(config, options, false);

  const session: Session = { megaStarted: false, caffeinateProc: null, totalOk: 0, totalFail: 0, cleaningUp: false };
  const live = createLiveLine();

  const cleanup = async (fromSignal = false): Promise<void> => {
    if (session.cleaningUp) return;
    session.cleaningUp = true;
    if (fromSignal && live.isActive()) process.stdout.write("\n");
    live.reset();
    session.caffeinateProc?.kill();
    session.caffeinateProc = null;
    await stopMega(session);
  };

  const onSignal = (): void => void cleanup(true).finally(() => process.exit(130));
  process.on("SIGINT", onSignal);
  process.on("SIGTERM", onSignal);

  try {
    if (options.keepAwake && !options.dryRun) {
      if (Bun.which("caffeinate")) {
        session.caffeinateProc = Bun.spawn(["caffeinate", "-i", "-w", String(process.pid)], {
          stdout: "ignore",
          stderr: "ignore",
        });
        console.log(c.dim("Keep-awake enabled (caffeinate -i): preventing idle standby; display may still turn off."));
      } else {
        console.error("Warning: caffeinate not found; system may sleep normally.");
      }
    }

    for (let iteration = 1; ; iteration++) {
      const tabs =
        options.explicitUrls.length > 0
          ? iteration === 1
            ? options.explicitUrls.map((url) => ({ id: "", title: url, url }))
            : []
          : await collectChromeTabs(options.sortSmallest);

      if (options.dryRun) {
        const partialFiles = await listFiles(config.videosDir, (n) => /^\.getxfer\..*\.mega$/.test(n));
        printDryRunPreview(options, tabs, partialFiles);
        await runExtractStep(config, options);
        await runMoveStep(config, options, false);
        break;
      }

      const quotaHit = await runDownloadIteration({ config, options, session, live, tabs, iteration });

      await runExtractStep(config, options);
      await runMoveStep(config, options, quotaHit !== null);

      if (quotaHit) {
        if (options.waitOnQuota) {
          session.totalOk += await waitForQuotaLift({ config, live, quotaHit });
          continue;
        }
        console.log("");
        await stopMega(session);
        printQuotaReminder(options, quotaHit);
        break;
      }

      if (session.megaStarted) {
        console.log("");
        await stopMega(session);
      }
      if (iteration > 1) {
        section("All Done");
        console.log(`Total downloads: ${session.totalOk} succeeded, ${session.totalFail} failed across ${iteration} iteration(s).`);
      }
      break;
    }
  } finally {
    process.off("SIGINT", onSignal);
    process.off("SIGTERM", onSignal);
    await cleanup(false);
  }
}

async function runDownloadIteration(params: {
  readonly config: Config;
  readonly options: CliOptions;
  readonly session: Session;
  readonly live: LiveLine;
  readonly tabs: readonly ChromeTab[];
  readonly iteration: number;
}): Promise<QuotaHit | null> {
  const { config, options, session, live, tabs, iteration } = params;
  requireCommands(["mega-get", "mega-quit", "mega-transfers"]);
  await mkdir(config.videosDir, { recursive: true });

  // Capture log offset BEFORE starting MEGAcmd so startup overquota events are caught
  const logStartLine = await countFileLines(config.megaServerLog);
  await ensureMegaStarted(session);

  let iterFail = 0;
  if (tabs.length > 0) {
    const order = options.sortSmallest && options.explicitUrls.length === 0 ? "smallest first" : "tab order";
    section(iteration === 1 ? "Queueing MEGA Transfers" : `Iteration ${iteration}: Queueing New Tabs`);
    console.log(`Found ${tabs.length} mega.nz file link(s) (${order}):`);
    iterFail += await queueTabUrls(config, options, tabs);
  }

  const mon = await monitorTransfers({ config, live, logStartLine });
  const iterOk = mon.completed;
  iterFail += mon.failed;

  if (tabs.length === 0 && !mon.hadTransfers && iteration === 1) {
    console.log("No mega.nz file URLs or queued transfers found.");
  }

  session.totalOk += iterOk;
  session.totalFail += iterFail;

  if (iterOk > 0 || iterFail > 0) {
    const rem = mon.quotaHit ? `, ${mon.quotaHit.remaining.length} remaining (quota)` : "";
    console.log(`\nDownloads (iteration ${iteration}): ${iterOk} succeeded, ${iterFail} failed${rem}.`);
  }
  return mon.quotaHit;
}

// ============================================================================
// CLI & Config
// ============================================================================

const USAGE = `Usage: MegaDownload.ts [options] [mega-url ...]

Queues mega.nz file links from Chrome (smallest-first by default) into MEGAcmd,
closes tabs right away, monitors live progress, extracts archives via
MegaExtract.sh, wakes the target PC via Wake-on-LAN, mounts the SMB share via
macOS Login Keychain, and moves media into Shows/, Movies/, or the share root.

On MEGA transfer quota hits, exact progress is shown for all remaining items,
completed files are extracted & moved, then the script waits for the quota to
lift (sleeping normally unless --keep-awake is passed) and continues iterating.

Options:
  --tab-order        Keep Chrome tab order instead of sorting smallest-first
  --no-wait          Exit after extract/move on quota hit instead of waiting
  --wait-quota       Wait out MEGA's quota and continue iterating (default)
  --keep-awake       Prevent macOS idle sleep via caffeinate -i (display sleeps)
  --keep-tabs        Do not close Chrome tabs after queueing transfers
  --move-only        Skip Chrome/MEGAcmd/extract; only wake, mount, and move
  --no-move          Download and extract locally without waking/moving
  --no-extract       Skip running MegaExtract.sh
  --dest <path>      Override destination directory on share (disables heuristics)
  --reset-password   Re-prompt and update SMB password in macOS Login Keychain
  --dry-run          Preview tabs, queued items, destinations, and space check
  -h, --help         Show this help`;

export function parseCli(argv: readonly string[]) {
  try {
    const { values, positionals } = parseArgs({
      args: [...argv],
      allowPositionals: true,
      strict: true,
      options: {
        "tab-order": { type: "boolean", default: false },
        "no-wait": { type: "boolean", default: false },
        "wait-quota": { type: "boolean", default: false },
        "keep-awake": { type: "boolean", default: false },
        "keep-tabs": { type: "boolean", default: false },
        "move-only": { type: "boolean", default: false },
        "no-move": { type: "boolean", default: false },
        "no-extract": { type: "boolean", default: false },
        "reset-password": { type: "boolean", default: false },
        "dry-run": { type: "boolean", default: false },
        dest: { type: "string", default: "" },
        help: { type: "boolean", short: "h", default: false },
      },
    });

    for (const url of positionals) {
      if (!/^https?:\/\/mega\.nz\//.test(url)) {
        console.error(`Unknown option or invalid URL: ${url}\n${USAGE}`);
        process.exit(2);
      }
    }

    let waitOnQuota = true;
    for (const arg of argv) {
      if (arg === "--no-wait") waitOnQuota = false;
      if (arg === "--wait-quota") waitOnQuota = true;
    }

    return {
      closeTabs: !values["keep-tabs"],
      sortSmallest: !values["tab-order"],
      waitOnQuota,
      keepAwake: values["keep-awake"],
      moveOnly: values["move-only"],
      noMove: values["no-move"],
      noExtract: values["no-extract"],
      dryRun: values["dry-run"],
      resetPassword: values["reset-password"],
      destOverride: values.dest,
      explicitUrls: positionals as readonly string[],
      help: values.help,
    };
  } catch (err) {
    console.error(`${err instanceof Error ? err.message : String(err)}\n${USAGE}`);
    process.exit(2);
  }
}

export function parseEnvText(text: string, homeDir = os.homedir()): Record<string, string> {
  const out: Record<string, string> = {};
  for (const raw of text.split(/\r?\n/)) {
    const trimmed = raw.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const m = trimmed.match(/^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$/);
    if (!m) continue;
    let val = m[2]!.trim();
    if (val.startsWith("'") && val.endsWith("'") && val.length >= 2) {
      val = val.slice(1, -1);
    } else if (val.startsWith('"') && val.endsWith('"') && val.length >= 2) {
      val = val.slice(1, -1).replace(/\$\{?HOME\}?/g, homeDir);
    } else {
      val = val.replace(/\s+#.*$/, "").replace(/\$\{?HOME\}?/g, homeDir);
    }
    out[m[1]!] = val;
  }
  return out;
}

export function buildConfig(scriptDir: string, envFile: string, env: Record<string, string | undefined>) {
  const home = os.homedir();
  const videosDir = env.MEGA_VIDEOS_DIR || path.join(home, "Downloads", "Videos");
  const smbShare = env.WINPC_SHARE || "Videos";
  return {
    scriptDir,
    envFile,
    dlDir: env.MEGA_DL_DIR || path.join(home, "Downloads"),
    videosDir,
    extractScript: env.MEGA_EXTRACT_SCRIPT || path.join(scriptDir, "MegaExtract.sh"),
    megaServerLog: env.MEGA_SERVER_LOG || path.join(home, ".megaCmd", "megacmdserver.log"),
    winpcMac: env.WINPC_MAC || "",
    smbHost: env.WINPC_HOST || "",
    smbRemoteHost: env.WINPC_REMOTE_HOST || "",
    wolSshHost: env.WINPC_WOL_SSH_HOST || "",
    smbShare,
    smbUser: env.WINPC_USER || "",
    mountPoint: `/Volumes/${smbShare}`,
    minFreeMb: Number(env.MIN_FREE_MB) || 512,
    wolTimeoutSec: Number(env.WOL_TIMEOUT_SEC) || 90,
    defaultQuotaWaitSec: Number(env.MEGA_DEFAULT_QUOTA_WAIT_SEC) || 18_000,
    quotaPollSec: Number(env.MEGA_QUOTA_POLL_SEC) || 30,
  };
}

// ============================================================================
// Chrome Tabs
// ============================================================================

const UNIT_BYTES: Record<string, number> = { b: 1, kb: 1024, mb: 1024 ** 2, gb: 1024 ** 3, tb: 1024 ** 4 };

export function parseSizeBytes(title: string): number {
  const m = title.match(/^(?:[^·]*·[ \u00a0]*)?(\d+(?:\.\d+)?)[ \u00a0]*(TB|GB|MB|KB|B)(?:[ \u00a0]|-|$)/i);
  return m ? Number(m[1]) * (UNIT_BYTES[m[2]!.toLowerCase()] ?? Number.MAX_SAFE_INTEGER) : Number.MAX_SAFE_INTEGER;
}

export function parseChromeTabsJson(jsonText: string, sortSmallest: boolean): ChromeTab[] {
  const parsed: unknown = JSON.parse(jsonText);
  const rawTabs = parsed && typeof parsed === "object" ? (parsed as { tabs?: unknown }).tabs : null;
  if (!Array.isArray(rawTabs)) return [];

  const seen = new Set<string>();
  const items: Array<ChromeTab & { idx: number; size: number }> = [];
  for (const raw of rawTabs) {
    if (!raw || typeof raw !== "object") continue;
    const { id, title, url } = raw as Record<string, unknown>;
    if (typeof url !== "string" || !/^https?:\/\/mega\.nz\/(file\/|#!)/.test(url) || seen.has(url)) continue;
    seen.add(url);
    const t = typeof title === "string" ? title : url;
    items.push({ id: id != null ? String(id) : "", title: t, url, idx: items.length, size: parseSizeBytes(t) });
  }
  if (sortSmallest) items.sort((a, b) => a.size - b.size || a.idx - b.idx);
  return items.map(({ id, title, url }) => ({ id, title, url }));
}

async function collectChromeTabs(sortSmallest: boolean): Promise<ChromeTab[]> {
  requireCommands(["chrome-cli"]);
  const res = await exec(["chrome-cli", "list", "tabs"], { env: { ...process.env, OUTPUT_FORMAT: "json" } });
  return res.exitCode === 0 && res.stdout.trim() ? parseChromeTabsJson(res.stdout, sortSmallest) : [];
}

// ============================================================================
// MEGAcmd Transfers, Quota Parsing & Monitoring
// ============================================================================

const isActiveState = (state: string): boolean => /^(ACTIVE|COMPLETING)$/i.test(state);

async function ensureMegaStarted(session: Session): Promise<void> {
  if (session.megaStarted) return;
  session.megaStarted = true;
  await exec(["mega-transfers", "--only-downloads", "--limit=1"]);
  if (Bun.which("mega-log")) {
    const cur = await exec(["mega-log", "-s"]);
    if (/FATAL|ERROR/.test(cur.stdout)) await exec(["mega-log", "-s", "WARNING"]);
  }
}

async function stopMega(session: Session): Promise<void> {
  if (!session.megaStarted) return;
  session.megaStarted = false;
  console.log("Stopping MEGAcmd server...");
  await exec(["mega-quit"]);
}

export function parseTransfersTable(output: string, videosDir: string): Transfer[] {
  const cleanDir = videosDir.replace(/\/+$/, "");
  const out: Transfer[] = [];
  for (const line of output.split(/\r?\n/)) {
    const cols = line.split("|").map((s) => s.trim());
    if (cols.length < 6 || !/^\d+$/.test(cols[1]!)) continue;
    const [, tag, src, dest, rawProg, state] = cols as [string, string, string, string, string, string];
    const cleanDest = dest.replace(/\/+$/, "");
    const name = path.basename(!cleanDest || cleanDest === cleanDir ? src : cleanDest);
    out.push({ tag, name, dest, progress: rawProg.replace(/\s+/g, " "), state });
  }
  return out;
}

async function listDownloadTransfers(videosDir: string): Promise<Transfer[]> {
  const res = await exec(["mega-transfers", "--only-downloads", "--path-display-size=1000", "--col-separator=|"]);
  return parseTransfersTable(res.stdout, videosDir);
}

/** Parses MEGAcmd server log chunk: null = no quota hit, 0 = hit (unknown wait), >0 = exact wait seconds. */
export function parseLogQuota(logChunk: string): number | null {
  const flat = logChunk.replace(/[\r\n]+/g, "  ");
  if (!/Transfer quota exceeded|Bandwidth overquota for|EOVERQUOTA/i.test(flat)) return null;

  // Priority 1: MEGASDK exact "Bandwidth overquota for <N> ds" (deciseconds) or "<N>" (seconds)
  const lastBw = [...flat.matchAll(/Bandwidth overquota for (\d+)(?:\s+(ds))?/gi)].at(-1);
  if (lastBw) {
    const num = Number(lastBw[1]);
    const secs = lastBw[2]?.toLowerCase() === "ds" ? Math.floor(num / 10) : num;
    if (secs >= 60 && secs <= 86_400) return secs;
  }

  // Priority 2: MEGAcmd human-readable "wait for X hours [Y minutes]"
  const lastWait = [
    ...flat.matchAll(/wait for (\d+)\s+(hours?|minutes?|seconds?)(?:\s+(?:and\s+)?(\d+)\s+(minutes?|seconds?))?/gi),
  ].at(-1);
  if (lastWait) {
    const toSec = (n: number, u: string) => (u.startsWith("h") ? n * 3600 : u.startsWith("m") ? n * 60 : n);
    let secs = toSec(Number(lastWait[1]), lastWait[2]!.toLowerCase());
    if (lastWait[3] && lastWait[4]) secs += toSec(Number(lastWait[3]), lastWait[4].toLowerCase());
    if (secs > 0) return secs;
  }
  return 0;
}

async function countFileLines(filePath: string): Promise<number> {
  if (!existsSync(filePath)) return 0;
  const text = await readFile(filePath, "utf8").catch(() => "");
  return text ? text.split("\n").length - (text.endsWith("\n") ? 1 : 0) : 0;
}

async function detectLogQuota(logPath: string, startLine: number): Promise<number | null> {
  if (!existsSync(logPath)) return null;
  const lines = (await readFile(logPath, "utf8").catch(() => "")).split("\n");
  const chunk = lines.slice(lines.length < startLine ? 0 : startLine).join("\n");
  return chunk.trim() ? parseLogQuota(chunk) : null;
}

async function queueTabUrls(config: Config, options: CliOptions, tabs: readonly ChromeTab[]): Promise<number> {
  const existing = await listDownloadTransfers(config.videosDir);
  const activeNames = new Set(existing.map((t) => t.name).filter(Boolean));
  let failed = 0;

  const closeNote = async (tabId: string): Promise<string> => {
    if (!tabId) return "";
    if (!options.closeTabs) return c.dim(" (kept)");
    await exec(["chrome-cli", "close", "-t", tabId]);
    return c.dim(" (closed)");
  };

  for (let i = 0; i < tabs.length; i++) {
    const tab = tabs[i]!;
    const idx = `[${i + 1}/${tabs.length}]`;
    if ([...activeNames].some((name) => tab.title.includes(name))) {
      console.log(`  ${idx} Already queued: ${tab.title}${await closeNote(tab.id)}`);
      continue;
    }

    const res = await exec(["mega-get", "-q", "--ignore-quota-warn", tab.url, config.videosDir]);
    if (res.exitCode === 0) {
      for (const t of await listDownloadTransfers(config.videosDir)) {
        if (t.name) activeNames.add(t.name);
      }
      console.log(`  ${idx} Queued: ${tab.title}${await closeNote(tab.id)}`);
    } else {
      console.error(`  ${idx} Failed to queue (exit ${res.exitCode}): ${tab.title}`);
      const msg = (res.stderr || res.stdout).trim();
      if (msg) console.error(`        ${msg}`);
      failed++;
    }
  }
  return failed;
}

function reportFinishedTransfers(params: {
  readonly tracked: Map<string, Transfer>;
  readonly currentTags: ReadonlySet<string>;
  readonly videosDir: string;
  readonly live: LiveLine;
  readonly labelPrefix?: string;
  readonly reportFailures?: boolean;
}): { completed: number; failed: number } {
  const { tracked, currentTags, videosDir, live, labelPrefix = "", reportFailures = true } = params;
  let completed = 0;
  let failed = 0;

  for (const [tag, prev] of [...tracked.entries()]) {
    if (currentTags.has(tag)) continue;
    live.clear();
    const onDisk = existsSync(prev.dest) || (prev.name !== "" && existsSync(path.join(videosDir, prev.name)));
    if (onDisk) {
      console.log(`  ${c.green("✓")} ${labelPrefix}${prev.name} ${c.dim(`(${parseProgress(prev.progress).totalSize})`)}`);
      completed++;
    } else if (reportFailures) {
      console.error(`  ${c.red("✗")} ${prev.name} (ended without local file; last: ${prev.progress})`);
      failed++;
    }
    tracked.delete(tag);
  }
  return { completed, failed };
}

async function monitorTransfers(params: {
  readonly config: Config;
  readonly live: LiveLine;
  readonly logStartLine: number;
}): Promise<{ quotaHit: QuotaHit | null; completed: number; failed: number; hadTransfers: boolean }> {
  const { config, live, logStartLine } = params;
  await exec(["mega-transfers", "-r", "-a"]);
  const initial = await listDownloadTransfers(config.videosDir);
  if (initial.length === 0) return { quotaHit: null, completed: 0, failed: 0, hadTransfers: false };

  section(`MEGA Downloads (${initial.length} in queue)`);
  const tracked = new Map(initial.map((t) => [t.tag, t]));
  let completed = 0;
  let failed = 0;
  let prevSig = "";
  let staleSec = 0;

  while (true) {
    const current = await listDownloadTransfers(config.videosDir);
    const currentTags = new Set(current.map((t) => t.tag));
    for (const t of current) tracked.set(t.tag, t);

    const finished = reportFinishedTransfers({ tracked, currentTags, videosDir: config.videosDir, live });
    completed += finished.completed;
    failed += finished.failed;

    if (current.length === 0) {
      live.clear();
      return { quotaHit: null, completed, failed, hadTransfers: true };
    }

    const active = current.filter((t) => isActiveState(t.state));
    const retrying = current.filter((t) => /^RETRYING$/i.test(t.state));
    if (active.length === 0 && retrying.length === 0 && current.every((t) => /^PAUSED$/i.test(t.state))) {
      await exec(["mega-transfers", "-r", "-a"]);
    }

    const focus = active[0] ?? retrying[0] ?? current[0]!;
    const bar = renderProgressBar(focus.progress, termCols() < 100 ? 12 : 20);
    const done = completed + failed;
    live.updateFitted(
      `  [${done + 1}/${done + current.length}] `,
      focus.name,
      bar ? ` | ${bar} ${focus.progress} (${focus.state})` : ` | ${focus.progress} (${focus.state})`,
    );

    const sig = current.map((t) => `${t.tag}:${t.progress}:${t.state}`).join(";");
    if (active.length === 0 && retrying.length > 0) {
      staleSec = sig === prevSig ? staleSec + 2 : 0;
      prevSig = sig;
      if (staleSec >= 4) {
        const logWait = await detectLogQuota(config.megaServerLog, logStartLine);
        if (logWait !== null || staleSec >= 20) {
          live.clear();
          const waitSec = logWait && logWait >= 60 ? logWait : config.defaultQuotaWaitSec;
          const targetEpochSec = nowSec() + waitSec;
          const resumeAt = formatResumeTime(targetEpochSec);
          console.log(c.yellow(`Quota exceeded — ${current.length} remaining (resumes ~${resumeAt}, ~${formatHms(waitSec)}):`));
          printRemainingTransfers(current);
          await exec(["mega-transfers", "-p", "-a"]);
          return { quotaHit: { remaining: current, waitSec, targetEpochSec, resumeAt }, completed, failed, hadTransfers: true };
        }
      }
    } else {
      staleSec = 0;
      prevSig = sig;
    }
    await Bun.sleep(2000);
  }
}

async function waitForQuotaLift(params: {
  readonly config: Config;
  readonly live: LiveLine;
  readonly quotaHit: QuotaHit;
}): Promise<number> {
  const { config, live } = params;
  let { targetEpochSec, resumeAt } = params.quotaHit;

  section("Waiting for MEGA Quota");
  const baseline = await listDownloadTransfers(config.videosDir);
  if (baseline.length === 0) return (console.log("No remaining transfers in queue."), 0);

  const waitStartedAt = nowSec();
  const baseTracked = new Map(baseline.map((t) => [t.tag, t]));
  const basePct = new Map(baseline.map((t) => [t.tag, parseProgress(t.progress).pctHundredths]));
  let current = baseline;

  console.log(`Polling local queue every ${config.quotaPollSec}s (auto-resumes if quota opens early; Ctrl+C to stop).`);
  await exec(["mega-transfers", "-r", "-a"]);

  const finishWait = (stillActive: ReadonlySet<string>, verb: string): number => {
    live.clear();
    const { completed } = reportFinishedTransfers({
      tracked: new Map(baseTracked),
      currentTags: stillActive,
      videosDir: config.videosDir,
      live,
      labelPrefix: "Completed during wait: ",
      reportFailures: false,
    });
    const now = nowSec();
    console.log(`${verb} at ${formatClockTime(now)} (waited ${formatHms(now - waitStartedAt)}).`);
    return completed;
  };

  let pollCounter = config.quotaPollSec;
  let probeCooldown = 0;
  let prevNow = nowSec();

  while (true) {
    let now = nowSec();
    let rem = targetEpochSec - now;
    let woke = false;

    // Detect macOS sleep/wake via wall-clock jump (>5s for a 1s sleep)
    if (now - prevNow > 5) {
      woke = true;
      live.update("  Woke from sleep — waiting for network and checking transfers...");
      await Bun.sleep(5000);
      now = nowSec();
      rem = targetEpochSec - now;
      pollCounter = config.quotaPollSec;
      probeCooldown = 0;
    }
    prevNow = now;

    if (pollCounter >= config.quotaPollSec || rem <= 0 || woke) {
      pollCounter = 0;
      current = await listDownloadTransfers(config.videosDir);
      if (current.length === 0) return finishWait(new Set(), "Remaining transfer(s) finished during wait");

      const seenTags = new Set(current.map((t) => t.tag));
      const lifted =
        current.length < baseline.length ||
        current.some((t) => isActiveState(t.state) || parseProgress(t.progress).pctHundredths > (basePct.get(t.tag) ?? 0));
      if (lifted) return finishWait(seenTags, "Quota lifted — continuing downloads");

      if ((rem <= 0 || woke) && probeCooldown === 0) {
        live.update(woke ? "  Woke from sleep — probing MEGAcmd transfers..." : "  Quota timer reached — probing MEGAcmd transfers...");
        const probeLogStart = await countFileLines(config.megaServerLog);
        await exec(["mega-transfers", "-p", "-a"]);
        await Bun.sleep(2000);
        await exec(["mega-transfers", "-r", "-a"]);
        await Bun.sleep(8000);

        const probed = await listDownloadTransfers(config.videosDir);
        if (probed.length === 0 || probed.some((t) => isActiveState(t.state))) {
          return finishWait(new Set(probed.map((t) => t.tag)), "Quota lifted — continuing downloads");
        }

        const newWait = await detectLogQuota(config.megaServerLog, probeLogStart);
        if ((newWait && newWait >= 60) || rem <= 0) {
          const nextWait = newWait && newWait >= 60 ? newWait : 300;
          targetEpochSec = nowSec() + nextWait;
          resumeAt = formatResumeTime(targetEpochSec);
        }
        rem = targetEpochSec - nowSec();
        probeCooldown = 30;
      }
    }

    if (probeCooldown > 0) probeCooldown--;
    const first = current[0]!;
    live.updateFitted(
      `  Waiting ${formatHms(rem)} (~${resumeAt.split(" ")[0]}) | ${current.length} left | `,
      first.name,
      ` | ${parseProgress(first.progress).pctLabel} (${first.state})`,
    );

    await Bun.sleep(1000);
    pollCounter++;
  }
}

// ============================================================================
// Extract, Wake-on-LAN, Keychain SMB Mount & Move
// ============================================================================

export function isExcludedVideoEntry(name: string): boolean {
  const lower = name.toLowerCase();
  return lower.startsWith(".") || /^mega.*\.sh$/.test(lower) || /\.(jar|rar|7z|part|mega)$/.test(lower);
}

export function classifyDest(params: {
  readonly itemPath: string;
  readonly sizeKb: number;
  readonly mountPoint: string;
  readonly destOverride: string;
  readonly dryRun: boolean;
  readonly dirExists?: (p: string) => boolean;
}): string {
  const { itemPath, sizeKb, mountPoint, destOverride, dryRun, dirExists = existsSync } = params;
  if (destOverride) return destOverride;
  const name = path.basename(itemPath);

  const tvRx = /(^|[._ (-])(S\d{1,2}E\d{1,3}([._ -]?E\d{1,3})?|\d{1,2}x\d{2}|Season[._ -]?\d{1,2}|S\d{2}|(Episode|Ep)[._ -]?\d{1,3})([._ )-]|$)/i;
  if (tvRx.test(name)) {
    const shows = path.join(mountPoint, "Shows");
    if (dryRun || dirExists(shows)) return shows;
  }

  const yearRx = /(^|[._ (-])(19|20)\d{2}([._ )-]|$)/;
  const tagRx = /(^|[._ -])(720p|1080p|2160p|4K|WEB[-.]?DL|WEBRip|BluRay|BDRip|BRRip|HDRip|DVDRip|REMUX|x264|x265|H\.?264|H\.?265|HEVC|YIFY|RARBG|NeoNoir)([._ -]|$)/i;
  if (yearRx.test(name) && (sizeKb >= 716_800 || (sizeKb >= 307_200 && tagRx.test(name)))) {
    const movies = path.join(mountPoint, "Movies");
    if (dryRun || dirExists(movies)) return movies;
  }
  return mountPoint;
}

async function runExtractStep(config: Config, options: CliOptions): Promise<void> {
  if (options.noExtract) return;
  const isArchive = (n: string) => /\.(rar|7z)$/i.test(n);
  const archives = [...(await listFiles(config.dlDir, isArchive)), ...(await listFiles(config.videosDir, isArchive))];
  if (archives.length === 0) return;

  section("Extract Archives");
  if (options.dryRun) return console.log(`[dry-run] Would run ${config.extractScript} on ${archives.length} archive(s).`);
  if (!existsSync(config.extractScript)) return console.error(`Warning: ${config.extractScript} not found; skipping extraction.`);
  if (existsSync(path.join(config.videosDir, ".MegaExtract"))) fail(`${config.videosDir}/.MegaExtract already exists; skipping extraction.`);

  console.log(`Running ${config.extractScript} on ${archives.length} archive(s)...`);
  const { exitCode } = await exec([config.extractScript], { inherit: true });
  if (exitCode !== 0) fail(`Extraction failed (exit ${exitCode}).`);
}

async function runMoveStep(config: Config, options: CliOptions, hasQuotaPending: boolean): Promise<void> {
  if (options.noMove) return;
  const candidates = await listFiles(config.videosDir, (n) => !isExcludedVideoEntry(n));
  if (candidates.length === 0) {
    if (options.moveOnly || options.dryRun || !hasQuotaPending) console.log(`\nNo media files in ${config.videosDir} to move.`);
    return;
  }
  if (!config.smbHost) fail(`WINPC_HOST is not set. Copy ${config.scriptDir}/.env.example to ${config.scriptDir}/.env and configure it.`);

  section(`Move to ${config.smbHost} (${config.mountPoint})`);
  const sizes = await Promise.all(candidates.map((p) => duKb(p)));
  const totalKb = sizes.reduce((a, b) => a + b, 0);

  if (options.dryRun) {
    if (await isMounted(config.mountPoint)) {
      console.log(`Free space before move: ${humanKb(await dfAvailKb(config.mountPoint))} (reserve: ${config.minFreeMb} MB)`);
    } else {
      console.log(`[dry-run] ${config.mountPoint} not mounted (would wake ${config.smbHost} and mount via Keychain).`);
    }
    console.log(`Queued to move: ${candidates.length} item(s) (${humanKb(totalKb)} total)\n`);
    candidates.forEach((item, i) => {
      const dest = classifyDest({ itemPath: item, sizeKb: sizes[i]!, mountPoint: config.mountPoint, destOverride: options.destOverride, dryRun: true });
      console.log(`  - ${path.basename(item).padEnd(60)} ${humanKb(sizes[i]!).padStart(10)} -> ${dest}`);
    });
    return;
  }

  await ensureShareMounted(config, options.resetPassword);

  const rsyncBin = Bun.which("rsync") ?? fail("Missing required command: rsync");
  const progressFlag = (await exec([rsyncBin, "--help"])).stdout.includes("--info=") ? "--info=progress2" : "--progress";

  console.log(`\nFree space before move: ${humanKb(await dfAvailKb(config.mountPoint))} (reserve: ${config.minFreeMb} MB)`);
  console.log(`Queued to move: ${candidates.length} item(s) (${humanKb(totalKb)} total)`);

  const reserveKb = config.minFreeMb * 1024;
  let moved = 0;
  let skipped = 0;

  for (let i = 0; i < candidates.length; i++) {
    const item = candidates[i]!;
    const itemKb = sizes[i]!;
    const availKb = await dfAvailKb(config.mountPoint);
    const dest = classifyDest({ itemPath: item, sizeKb: itemKb, mountPoint: config.mountPoint, destOverride: options.destOverride, dryRun: false });
    const rel = path.relative(config.mountPoint, dest);

    console.log("");
    if (availKb - itemKb < reserveKb) {
      console.log(`[${i + 1}/${candidates.length}] SKIP (not enough space): ${path.basename(item)} (${humanKb(itemKb)} needed, ${humanKb(availKb)} free)`);
      skipped++;
      continue;
    }

    console.log(`[${i + 1}/${candidates.length}] ${path.basename(item)} (${humanKb(itemKb)}) -> ${rel ? `${rel}/` : "(root)"}`);
    const { exitCode } = await exec([rsyncBin, "-ah", progressFlag, "--partial", "--remove-source-files", item, `${dest}/`], { inherit: true });
    if (exitCode === 0) {
      if (existsSync(item) && statSync(item).isDirectory()) await removeEmptyDirs(item);
      moved++;
    } else {
      console.error(`  Failed to move ${path.basename(item)}; kept locally.`);
      skipped++;
    }
  }

  console.log(`\nMove complete: ${moved} moved, ${skipped} skipped.`);
  if (await isMounted(config.mountPoint)) console.log(`Free space after move:  ${humanKb(await dfAvailKb(config.mountPoint))}`);
}

export function buildWolCommand(config: Pick<Config, "winpcMac" | "wolSshHost">): string[] {
  if (config.wolSshHost) {
    const quotedMac = `'${config.winpcMac.replace(/'/g, "'\\''")}'`;
    return ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", config.wolSshHost, `wakeonlan ${quotedMac}; sleep 2; wakeonlan ${quotedMac}`];
  }
  return ["wakeonlan", config.winpcMac];
}

async function findReachableSmbHost(hosts: readonly string[], timeoutMs = 2000): Promise<string | null> {
  const results = await Promise.all(hosts.map((h) => isTcpReachable(h, 445, timeoutMs)));
  const idx = results.findIndex(Boolean);
  return idx >= 0 ? hosts[idx]! : null;
}

async function ensureShareMounted(config: Config, resetPassword: boolean): Promise<void> {
  const hosts = [config.smbHost, config.smbRemoteHost].filter(Boolean);
  let targetHost: string | null = (await isTcpReachable(config.smbHost, 445, 2000))
    ? config.smbHost
    : config.smbRemoteHost && (await isTcpReachable(config.smbRemoteHost, 445, 2000))
      ? config.smbRemoteHost
      : null;
  if (!targetHost) targetHost = await wakeWinPc(config, hosts);

  if (await isMounted(config.mountPoint)) {
    const healthy = await readdir(config.mountPoint).then(() => true, () => false);
    if (healthy) return console.log(`${config.mountPoint} is already mounted.`);
    console.log(`Stale mount detected at ${config.mountPoint}; remounting...`);
    await exec(["diskutil", "unmount", "force", config.mountPoint]);
  }
  await ensureKeychainPassword(config, targetHost, resetPassword);

  process.stdout.write(`Mounting smb://${targetHost}/${config.smbShare} -> ${config.mountPoint}... `);
  const res = await exec(["osascript", "-e", `mount volume "smb://${targetHost}/${config.smbShare}"`]);
  if (res.exitCode !== 0) fail("failed.\nIf the SMB password changed, re-run with --reset-password.");

  for (let i = 0; i < 15; i++) {
    if (await isMounted(config.mountPoint)) return console.log("mounted.");
    await Bun.sleep(1000);
  }
  fail("timed out.");
}

async function wakeWinPc(config: Config, hosts: readonly string[]): Promise<string> {
  if (!config.winpcMac) fail(`${config.smbHost} is unreachable and WINPC_MAC is not configured in ${config.envFile}.`);
  requireCommands([config.wolSshHost ? "ssh" : "wakeonlan"]);

  const via = config.wolSshHost ? ` via ${config.wolSshHost}` : "";
  process.stdout.write(`Waking ${config.smbHost} (${config.winpcMac}${via})... `);

  if (config.wolSshHost) {
    const res = await exec(buildWolCommand(config));
    if (res.exitCode !== 0) fail(`failed via ssh ${config.wolSshHost}: ${(res.stderr || res.stdout).trim()}`);
  } else {
    await exec(["wakeonlan", config.winpcMac]);
    await Bun.sleep(2000);
    await exec(["wakeonlan", config.winpcMac]);
  }

  const startedAt = Date.now();
  while (true) {
    const reachable = await findReachableSmbHost(hosts, 2000);
    const elapsedSec = Math.floor((Date.now() - startedAt) / 1000);
    if (reachable) {
      const label = reachable === config.smbHost ? "" : ` via ${reachable}`;
      console.log(`reachable${label} (${elapsedSec}s).`);
      return reachable;
    }
    if (elapsedSec >= config.wolTimeoutSec) break;
    await Bun.sleep(2000);
  }
  const hint = config.smbRemoteHost ? ` (checked ${hosts.join(", ")} — is Tailscale connected?)` : "";
  fail(`timed out after ${config.wolTimeoutSec}s${hint}.`);
}

async function ensureKeychainPassword(config: Config, host: string, force: boolean): Promise<void> {
  if (!config.smbUser) return;
  if (!force && (await exec(["security", "find-internet-password", "-s", host, "-a", config.smbUser, "-r", "smb "])).exitCode === 0) return;
  console.log(`Enter SMB password for ${config.smbUser}@${host} (saved to macOS Login Keychain):`);
  const { exitCode } = await exec(
    [
      "security", "add-internet-password", "-U", "-a", config.smbUser, "-s", host, "-r", "smb ",
      "-D", "Network Password", "-T", "/System/Library/CoreServices/NetAuthAgent.app/Contents/MacOS/NetAuthSysAgent",
      "-T", "/sbin/mount_smbfs", "-w",
    ],
    { inherit: true },
  );
  if (exitCode !== 0) fail("Failed to store SMB password in Keychain.");
}

async function isMounted(mountPoint: string): Promise<boolean> {
  return (await exec(["mount"])).stdout.includes(` on ${mountPoint} (smbfs,`);
}

async function isTcpReachable(host: string, port: number, timeoutMs: number): Promise<boolean> {
  return new Promise((resolve) => {
    const s = net.createConnection({ host, port });
    const done = (ok: boolean) => (s.destroy(), resolve(ok));
    s.setTimeout(timeoutMs, () => done(false));
    s.once("connect", () => done(true));
    s.once("error", () => done(false));
  });
}

// ============================================================================
// Formatting, Terminal UI & System Helpers
// ============================================================================

const USE_COLOR = Boolean(process.stdout.isTTY) && !process.env.NO_COLOR;
const ansi = (code: string) => (s: string) => (USE_COLOR ? `\x1b[${code}m${s}\x1b[0m` : s);
const c = { boldCyan: ansi("1;36"), green: ansi("32"), red: ansi("31"), yellow: ansi("33"), dim: ansi("2") };

const section = (title: string): void => console.log(`\n${c.boldCyan(`=== ${title} ===`)}`);
const nowSec = (): number => Math.floor(Date.now() / 1000);
const termCols = (): number => Math.max(40, process.stdout.columns || 80);

function printRemainingTransfers(transfers: readonly Transfer[]): void {
  for (const t of transfers) console.log(`  • ${t.name} — ${t.progress} (${t.state})`);
}

function printDryRunPreview(options: CliOptions, tabs: readonly ChromeTab[], partialFiles: readonly string[]): void {
  if (tabs.length === 0 && partialFiles.length === 0) {
    return console.log("No mega.nz file URLs or queued transfers found.");
  }
  section("MEGA Downloads (dry-run)");
  if (partialFiles.length > 0) console.log(`Persisted partial transfer file(s): ${partialFiles.length}`);
  if (tabs.length > 0) {
    const order = options.sortSmallest && options.explicitUrls.length === 0 ? "smallest first" : "tab order";
    console.log(`Found ${tabs.length} mega.nz file link(s) (${order}):`);
    tabs.forEach((t, i) => console.log(`  ${String(i + 1).padStart(2)}. ${t.title}\n      ${t.url}`));
    if (options.closeTabs && options.explicitUrls.length === 0) {
      console.log("[dry-run] Would queue all tabs via mega-get -q and close Chrome tabs immediately.");
    }
  }
}

function printQuotaReminder(options: CliOptions, quotaHit: QuotaHit): void {
  section("Quota Reminder");
  const note = options.closeTabs && options.explicitUrls.length === 0 ? " (Chrome tabs already closed)" : "";
  console.log(`${quotaHit.remaining.length} transfer(s) remain queued in MEGAcmd${note}.`);
  printRemainingTransfers(quotaHit.remaining);
  console.log(`Quota should lift around: ${quotaHit.resumeAt}`);
  console.log(`Re-run: ${path.basename(import.meta.path)}`);
}

export function parseProgress(progress: string): { pctHundredths: number; pctLabel: string; totalSize: string } {
  const pm = progress.match(/(\d+(?:\.\d+)?)%/);
  const sm = progress.match(/of\s+(.+)$/i);
  return {
    pctHundredths: pm ? Math.round(Number(pm[1]) * 100) : 0,
    pctLabel: pm ? `${pm[1]}%` : progress,
    totalSize: sm ? sm[1]!.trim() : progress,
  };
}

export function renderProgressBar(progress: string, width = 20): string {
  const m = progress.match(/(\d+(?:\.\d+)?)%/);
  if (!m) return "";
  const filled = Math.min(width, Math.round((Math.min(100, Math.max(0, Number(m[1]))) * width) / 100));
  return `[${"#".repeat(filled)}${".".repeat(width - filled)}]`;
}

export function humanKb(kb: number): string {
  if (kb >= 1_048_576) return `${(kb / 1_048_576).toFixed(2)} GB`;
  if (kb >= 1024) return `${(kb / 1024).toFixed(1)} MB`;
  return `${Math.round(kb)} KB`;
}

export function formatHms(sec: number): string {
  const s = Math.max(0, Math.floor(sec));
  return [Math.floor(s / 3600), Math.floor((s % 3600) / 60), s % 60].map((n) => String(n).padStart(2, "0")).join(":");
}

export function formatClockTime(epochSec: number): string {
  const d = new Date(epochSec * 1000);
  return `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`;
}

export function formatResumeTime(epochSec: number): string {
  const d = new Date(epochSec * 1000);
  const p = (n: number) => String(n).padStart(2, "0");
  const day = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"][d.getDay()]!;
  return `${formatClockTime(epochSec)} (${day} ${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())})`;
}

export function truncateText(text: string, maxLen: number): string {
  if (maxLen <= 3) return text.slice(0, Math.max(0, maxLen));
  return text.length > maxLen ? `${text.slice(0, maxLen - 3)}...` : text;
}

interface LiveLine {
  readonly update: (line: string) => void;
  readonly updateFitted: (prefix: string, name: string, suffix: string) => void;
  readonly clear: () => void;
  readonly reset: () => void;
  readonly isActive: () => boolean;
}

function createLiveLine(): LiveLine {
  let active = false;
  const update = (line: string): void => {
    process.stdout.write(`\r\x1b[K${truncateText(line, termCols() - 1)}`);
    active = true;
  };
  return {
    update,
    updateFitted(prefix: string, name: string, suffix: string) {
      const budget = Math.max(8, termCols() - prefix.length - suffix.length - 2);
      update(`${prefix}${truncateText(name, budget)}${suffix}`);
    },
    clear() {
      if (!active) return;
      process.stdout.write("\r\x1b[K");
      active = false;
    },
    reset: () => { active = false; },
    isActive: () => active,
  };
}

async function listFiles(dir: string, predicate: (name: string) => boolean): Promise<string[]> {
  if (!existsSync(dir)) return [];
  return (await readdir(dir).catch(() => [])).filter(predicate).sort().map((n) => path.join(dir, n));
}

async function duKb(targetPath: string): Promise<number> {
  return Number((await exec(["du", "-sk", targetPath])).stdout.trim().split(/\s+/)[0]) || 0;
}

async function dfAvailKb(mountPoint: string): Promise<number> {
  const line = (await exec(["df", "-k", mountPoint])).stdout.trim().split(/\r?\n/)[1] ?? "";
  return Number(line.trim().split(/\s+/)[3]) || 0;
}

async function removeEmptyDirs(dirPath: string): Promise<void> {
  for (const name of await readdir(dirPath).catch(() => [])) {
    const full = path.join(dirPath, name);
    if (existsSync(full) && statSync(full).isDirectory()) await removeEmptyDirs(full);
  }
  if ((await readdir(dirPath).catch(() => [])).length === 0) await rm(dirPath, { recursive: true, force: true }).catch(() => undefined);
}

function requireCommands(cmds: readonly string[]): void {
  for (const cmd of cmds) if (!Bun.which(cmd)) fail(`Missing required command: ${cmd}`);
}

function fail(message: string): never {
  console.error(c.red(message));
  process.exit(1);
}

async function exec(
  cmd: readonly string[],
  opts?: { inherit?: boolean; env?: Record<string, string | undefined> },
): Promise<{ stdout: string; stderr: string; exitCode: number }> {
  if (opts?.inherit) {
    const proc = Bun.spawn([...cmd], { stdin: "inherit", stdout: "inherit", stderr: "inherit", env: opts.env });
    return { stdout: "", stderr: "", exitCode: await proc.exited };
  }
  const proc = Bun.spawn([...cmd], { stdout: "pipe", stderr: "pipe", env: opts?.env });
  const [stdout, stderr, exitCode] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited]);
  return { stdout, stderr, exitCode };
}

if (import.meta.main) {
  await main();
}
