#!/usr/bin/env bun

type MacosDep = Record<string, string[]>;

interface CaskApiEntry {
  token: string;
  version: string;
  depends_on?: { macos?: MacosDep };
  variations?: Record<string, { version?: string; depends_on?: { macos?: MacosDep } }>;
}

interface FormulaApiEntry {
  name: string;
  versions?: { stable?: string };
  requirements?: Array<{ name: string; version?: string | null }>;
  variations?: Record<string, { version?: string; requirements?: Array<{ name: string; version?: string | null }> }>;
}

interface Finding {
  kind: "cask" | "formula";
  name: string;
  status: "blocked" | "capped";
  current: string;
  latest: string;
  requirement: string;
  source: "installed" | "arg" | "brew.sh";
}

const OS_CODENAMES: Record<number, string> = {
  13: "ventura",
  14: "sonoma",
  15: "sequoia",
  26: "tahoe",
};

const run = (cmd: string[]): string => {
  const proc = Bun.spawnSync(cmd, { stdout: "pipe", stderr: "pipe" });
  return proc.stdout.toString().trim();
};

const parseMajor = (v: string): number => Number.parseInt(v.split(".")[0] ?? "0", 10) || 0;
const baseVersion = (v: string): string => v.split(",")[0] ?? v;

const formatMacosReq = (dep?: MacosDep): { req: string; minMajor: number } => {
  if (!dep) return { req: "", minMajor: 0 };
  let minMajor = 0;
  const parts: string[] = [];
  for (const [op, vals] of Object.entries(dep)) {
    if (!vals?.length) continue;
    for (const v of vals) {
      const m = parseMajor(String(v));
      if (m > minMajor) minMajor = m;
    }
    parts.push(`${op} ${vals.join(", ")}`);
  }
  return { req: parts.join(" & "), minMajor };
};

const extractBrewShPackages = async (path: string): Promise<string[]> => {
  const text = await Bun.file(path).text();
  const pkgs = new Set<string>();
  const re = /^\s*#?\s*(?:SSH=1\s+)?brew\s+install\s+([^\n#]+)/gm;
  for (const match of text.matchAll(re)) {
    const tokens = match[1].trim().split(/\s+/);
    for (const tok of tokens) {
      if (!tok || tok.startsWith("-")) continue;
      const name = tok.includes("/") ? tok.split("/").pop()! : tok;
      if (/^[a-z0-9][a-z0-9._@-]*$/i.test(name)) pkgs.add(name);
    }
  }
  return [...pkgs];
};

const printTable = (title: string, rows: Finding[]) => {
  console.log(`\n=== ${title} (${rows.length}) ===`);
  if (!rows.length) {
    console.log("  (none)");
    return;
  }
  const wName = Math.max(10, ...rows.map((r) => r.name.length));
  const wCur = Math.max(10, ...rows.map((r) => r.current.length));
  const wLat = Math.max(7, ...rows.map((r) => r.latest.length));
  console.log(
    `  ${"PACKAGE".padEnd(wName)}  ${"TYPE".padEnd(7)}  ${"ON THIS OS".padEnd(wCur)}  ${"LATEST".padEnd(wLat)}  REQUIREMENT`
  );
  for (const r of rows.sort((a, b) => a.name.localeCompare(b.name))) {
    console.log(
      `  ${r.name.padEnd(wName)}  ${r.kind.padEnd(7)}  ${r.current.padEnd(wCur)}  ${r.latest.padEnd(wLat)}  ${r.requirement}`
    );
  }
};

const main = async () => {
  const args = process.argv.slice(2);
  let scanBrewSh = false;
  const extraPkgs: string[] = [];

  for (const arg of args) {
    if (arg === "-h" || arg === "--help") {
      console.log(`Usage: brew-macos-blocked.ts [--brew-sh] [package ...]

Lists installed Homebrew casks/formulae (plus optional packages or entries in
install/macos/brew.sh) that require a newer macOS version or are silently
capped at an older version on your current macOS.

Options:
  --brew-sh   Also check packages (including commented ones) in install/macos/brew.sh`);
      process.exit(0);
    } else if (arg === "--brew-sh") {
      scanBrewSh = true;
    } else {
      extraPkgs.push(arg);
    }
  }

  const curVer = run(["sw_vers", "-productVersion"]);
  const curMajor = parseMajor(curVer);
  const arch = run(["uname", "-m"]);
  const osName = OS_CODENAMES[curMajor] ?? "";
  const osKey = arch === "arm64" && osName ? `arm64_${osName}` : osName;

  console.log(`Current macOS: ${curVer} (${osKey || `major ${curMajor}`})`);

  const installedCasks = new Set(run(["brew", "list", "--cask", "-1"]).split(/\s+/).filter(Boolean));
  const installedFormulae = new Set(run(["brew", "list", "--formula", "-1"]).split(/\s+/).filter(Boolean));

  const brewShSet = new Set<string>();
  if (scanBrewSh) {
    const brewShPath = new URL("../install/macos/brew.sh", import.meta.url).pathname;
    for (const p of await extractBrewShPackages(brewShPath)) {
      if (!installedCasks.has(p) && !installedFormulae.has(p)) brewShSet.add(p);
    }
  }
  const extraSet = new Set(extraPkgs);

  const [casksRes, formulaeRes] = await Promise.all([
    fetch("https://formulae.brew.sh/api/cask.json"),
    fetch("https://formulae.brew.sh/api/formula.json"),
  ]);
  const casks = (await casksRes.json()) as CaskApiEntry[];
  const formulae = (await formulaeRes.json()) as FormulaApiEntry[];

  const installedFindings: Finding[] = [];
  const otherFindings: Finding[] = [];

  for (const c of casks) {
    const source: Finding["source"] | null = installedCasks.has(c.token)
      ? "installed"
      : extraSet.has(c.token)
        ? "arg"
        : brewShSet.has(c.token)
          ? "brew.sh"
          : null;
    if (!source) continue;

    const { req, minMajor } = formatMacosReq(c.depends_on?.macos);
    const curVar = (osKey && c.variations?.[osKey]) || (osName && c.variations?.[osName]) || undefined;
    const varVer = curVar?.version;

    if (minMajor > curMajor) {
      const entry: Finding = {
        kind: "cask",
        name: c.token,
        status: "blocked",
        current: "blocked",
        latest: baseVersion(c.version),
        requirement: `macOS ${req}`,
        source,
      };
      (source === "installed" ? installedFindings : otherFindings).push(entry);
    } else if (varVer && baseVersion(varVer) !== baseVersion(c.version)) {
      const entry: Finding = {
        kind: "cask",
        name: c.token,
        status: "capped",
        current: baseVersion(varVer),
        latest: baseVersion(c.version),
        requirement: `capped on ${osName || `macOS ${curMajor}`}`,
        source,
      };
      (source === "installed" ? installedFindings : otherFindings).push(entry);
    }
  }

  for (const f of formulae) {
    const source: Finding["source"] | null = installedFormulae.has(f.name)
      ? "installed"
      : extraSet.has(f.name)
        ? "arg"
        : brewShSet.has(f.name)
          ? "brew.sh"
          : null;
    if (!source) continue;

    const macReqs = (f.requirements ?? []).filter((r) => r.name === "macos" && r.version);
    const maxReq = Math.max(0, ...macReqs.map((r) => parseMajor(String(r.version))));
    if (maxReq > curMajor) {
      const entry: Finding = {
        kind: "formula",
        name: f.name,
        status: "blocked",
        current: "blocked",
        latest: f.versions?.stable ?? "?",
        requirement: `macOS >= ${maxReq}`,
        source,
      };
      (source === "installed" ? installedFindings : otherFindings).push(entry);
    }
  }

  printTable("Installed packages blocked or capped by current macOS", installedFindings);
  if (scanBrewSh || extraPkgs.length > 0) {
    printTable("Requested / brew.sh packages blocked or capped by current macOS", otherFindings);
  }
};

await main();
