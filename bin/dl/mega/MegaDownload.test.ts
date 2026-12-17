import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { existsSync } from "node:fs";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import {
  classifyDest,
  extractTitleFilename,
  formatHms,
  humanKb,
  isExcludedVideoEntry,
  parseChromeTabsJson,
  parseCli,
  parseEnvText,
  parseLogQuota,
  parseProgress,
  parseSizeBytes,
  parseTransfersTable,
  readQueueFile,
  removeQueueEntryByName,
  renderProgressBar,
  truncateText,
  upsertQueueEntry,
} from "./MegaDownload.ts";

describe("parseCli", () => {
  test("uses sensible defaults", () => {
    const opts = parseCli([]);
    expect(opts).toEqual({
      closeTabs: true,
      sortSmallest: true,
      waitOnQuota: true,
      keepAwake: false,
      moveOnly: false,
      noMove: false,
      noExtract: false,
      dryRun: false,
      resetPassword: false,
      destOverride: "",
      explicitUrls: [],
      help: false,
    });
  });

  test("parses flags and mega URLs", () => {
    const opts = parseCli([
      "--tab-order",
      "--no-wait",
      "--keep-awake",
      "--keep-tabs",
      "--dest",
      "/Volumes/Videos/Other",
      "https://mega.nz/file/abc#key",
    ]);
    expect(opts.sortSmallest).toBe(false);
    expect(opts.waitOnQuota).toBe(false);
    expect(opts.keepAwake).toBe(true);
    expect(opts.closeTabs).toBe(false);
    expect(opts.destOverride).toBe("/Volumes/Videos/Other");
    expect(opts.explicitUrls).toEqual(["https://mega.nz/file/abc#key"]);
  });

  test("last wait flag wins", () => {
    expect(parseCli(["--no-wait", "--wait-quota"]).waitOnQuota).toBe(true);
    expect(parseCli(["--wait-quota", "--no-wait"]).waitOnQuota).toBe(false);
  });
});

describe("parseEnvText", () => {
  test("parses quoted, unquoted, comments, and HOME expansion", () => {
    const env = parseEnvText(
      `
      # comment
      WINPC_HOST="MyPC"
      export WINPC_USER='alice@example.com'
      MEGA_VIDEOS_DIR="$HOME/Downloads/Videos"
      MIN_FREE_MB=1024 # inline comment
      `,
      "/Users/tester",
    );
    expect(env).toEqual({
      WINPC_HOST: "MyPC",
      WINPC_USER: "alice@example.com",
      MEGA_VIDEOS_DIR: "/Users/tester/Downloads/Videos",
      MIN_FREE_MB: "1024",
    });
  });
});

describe("Chrome tab parsing", () => {
  test("parses sizes and sorts smallest first while deduplicating URLs", () => {
    const json = JSON.stringify({
      tabs: [
        { id: 1, title: "Google", url: "https://google.com" },
        { id: 2, title: "2.03 GB - Wicker.2026.rar", url: "https://mega.nz/file/wicker#k2" },
        { id: 3, title: "1.72 GB - Rocky.2026.rar", url: "https://mega.nz/file/rocky#k1" },
        { id: 4, title: "1.72 GB - Rocky.2026.rar", url: "https://mega.nz/file/rocky#k1" },
        { id: 5, title: "Download - MEGA", url: "https://mega.nz/file/unknown#k3" },
      ],
    });

    const sorted = parseChromeTabsJson(json, true);
    expect(sorted.map((t) => t.id)).toEqual(["3", "2", "5"]);

    const tabOrder = parseChromeTabsJson(json, false);
    expect(tabOrder.map((t) => t.id)).toEqual(["2", "3", "5"]);
  });

  test("extracts filenames from tab titles", () => {
    expect(extractTitleFilename("1.82 GB - Clayface.2026.rar")).toBe("Clayface.2026.rar");
    expect(extractTitleFilename("1.82 GB - Clayface.2026.rar - MEGA")).toBe("Clayface.2026.rar");
    expect(extractTitleFilename("Download - MEGA")).toBe("");
    expect(parseSizeBytes("500 MB - Sample.rar")).toBe(500 * 1024 * 1024);
  });
});

describe("parseTransfersTable", () => {
  test("parses pipe-separated mega-transfers output and collapses progress whitespace", () => {
    const raw = [
      "[Initiating MEGAcmd server in background. Log: /tmp/megacmdserver.log]",
      "TYPE|TAG|SOURCEPATH|DESTINYPATH|PROGRESS|STATE",
      "⇓|12|/public/Clayface.rar|/Users/test/Downloads/Videos/Clayface.rar|80.94% of 1862.58 MB|RETRYING",
      "⇓|13|/public/Wicker.rar|/Users/test/Downloads/Videos/Wicker.rar|0.00% of    2.03 GB|QUEUED",
    ].join("\n");

    const rows = parseTransfersTable(raw, "/Users/test/Downloads/Videos");
    expect(rows).toEqual([
      {
        tag: "12",
        name: "Clayface.rar",
        dest: "/Users/test/Downloads/Videos/Clayface.rar",
        progress: "80.94% of 1862.58 MB",
        state: "RETRYING",
      },
      {
        tag: "13",
        name: "Wicker.rar",
        dest: "/Users/test/Downloads/Videos/Wicker.rar",
        progress: "0.00% of 2.03 GB",
        state: "QUEUED",
      },
    ]);
  });
});

describe("parseLogQuota", () => {
  test("prefers exact MEGASDK decisecond overquota time over truncated whole-hour cmd message", () => {
    const log = [
      "2026-12-17_22-59-38.344296 sdk WARN Bandwidth overquota for 140230 ds [megaclient.cpp:1707]",
      "2026-12-17_22-59-38.344333 cmd WARN Transfer quota exceeded. You can't continue downloading.",
      "Upgrade your account or you can wait for 3 hours until more free quota becomes available for you.",
    ].join("\n");
    expect(parseLogQuota(log)).toBe(14023);
  });

  test("handles plain seconds, human-readable durations, negative SDK bug, and non-quota logs", () => {
    expect(parseLogQuota("sdk WARN Bandwidth overquota for 15320")).toBe(15320);
    expect(parseLogQuota("Transfer quota exceeded ... wait for 2 hours and 30 minutes")).toBe(9000);
    expect(parseLogQuota("Transfer quota exceeded ... wait for 45 minutes")).toBe(2700);
    expect(parseLogQuota("sdk WARN Bandwidth overquota for -99999 ds")).toBe(0);
    expect(parseLogQuota("cmd INFO Login complete")).toBeNull();
  });
});

describe("classifyDest & isExcludedVideoEntry", () => {
  const dirExists = () => true;

  test("routes TV shows, movies, fallback, and overrides", () => {
    expect(
      classifyDest({
        itemPath: "/tmp/Severance.S02E03.1080p.mkv",
        sizeKb: 900_000,
        mountPoint: "/Volumes/Videos",
        destOverride: "",
        dryRun: false,
        dirExists,
      }),
    ).toBe("/Volumes/Videos/Shows");

    expect(
      classifyDest({
        itemPath: "/tmp/Clayface.2026.1080p.WEBRip.x265-YIFY.mp4",
        sizeKb: 1_800_000,
        mountPoint: "/Volumes/Videos",
        destOverride: "",
        dryRun: false,
        dirExists,
      }),
    ).toBe("/Volumes/Videos/Movies");

    expect(
      classifyDest({
        itemPath: "/tmp/HomeClip.mp4",
        sizeKb: 50_000,
        mountPoint: "/Volumes/Videos",
        destOverride: "",
        dryRun: false,
        dirExists,
      }),
    ).toBe("/Volumes/Videos");

    expect(
      classifyDest({
        itemPath: "/tmp/Clayface.2026.1080p.mp4",
        sizeKb: 1_800_000,
        mountPoint: "/Volumes/Videos",
        destOverride: "/Volumes/Videos/Custom",
        dryRun: false,
        dirExists,
      }),
    ).toBe("/Volumes/Videos/Custom");
  });

  test("excludes hidden, partial, script, and archive files", () => {
    expect(isExcludedVideoEntry(".getxfer.123.mega")).toBe(true);
    expect(isExcludedVideoEntry(".mega_queue.json")).toBe(true);
    expect(isExcludedVideoEntry("Movie.rar")).toBe(true);
    expect(isExcludedVideoEntry("MegaDownload.sh")).toBe(true);
    expect(isExcludedVideoEntry("Clayface.2026.1080p.mkv")).toBe(false);
  });
});

describe("formatting helpers", () => {
  test("formats progress bars, sizes, HMS, and truncation", () => {
    expect(renderProgressBar("50.00% of 1800 MB", 10)).toBe("[#####.....]");
    expect(parseProgress("80.94% of 1862.58 MB")).toEqual({
      pctHundredths: 8094,
      pctLabel: "80.94%",
      totalSize: "1862.58 MB",
    });
    expect(formatHms(14023)).toBe("03:53:43");
    expect(humanKb(2_097_152)).toBe("2.00 GB");
    expect(humanKb(5120)).toBe("5.0 MB");
    expect(truncateText("VeryLongMovieTitle.mkv", 12)).toBe("VeryLongM...");
  });
});

describe("queue store persistence", () => {
  let tmpDir = "";
  let queueFile = "";

  beforeEach(async () => {
    tmpDir = await mkdtemp(path.join(os.tmpdir(), "mega-queue-test-"));
    queueFile = path.join(tmpDir, ".mega_queue.json");
  });

  afterEach(async () => {
    await rm(tmpDir, { recursive: true, force: true });
  });

  test("upserts, deduplicates, removes by name, and deletes empty file", async () => {
    await upsertQueueEntry(queueFile, { url: "https://mega.nz/file/1#a", filename: "a.rar", title: "1 GB - a.rar" });
    await upsertQueueEntry(queueFile, { url: "https://mega.nz/file/2#b", filename: "b.rar", title: "2 GB - b.rar" });
    await upsertQueueEntry(queueFile, { url: "https://mega.nz/file/1#a", filename: "a-new.rar", title: "1 GB - a.rar" });

    expect(await readQueueFile(queueFile)).toHaveLength(2);
    await removeQueueEntryByName(queueFile, "a-new.rar");
    expect((await readQueueFile(queueFile)).map((e) => e.filename)).toEqual(["b.rar"]);

    await removeQueueEntryByName(queueFile, "b.rar");
    expect(existsSync(queueFile)).toBe(false);
  });
});
