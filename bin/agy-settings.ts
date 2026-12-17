#!/usr/bin/env bun

import { mkdir, rename } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, resolve } from "node:path";

const DEFAULT_SCHEMA_URL = "https://antigravity.google/schemas/v1/settings.json";
const DEFAULT_TARGET_PATH = resolve(homedir(), ".gemini/antigravity-cli/settings.json");

const MACHINE_LOCAL_KEYS = new Set([
  "trustedWorkspaces",
  "gcp",
  "customModelsConfig",
  "sandboxProxy",
]);

const PERMISSION_BUCKETS = ["allow", "ask", "deny"] as const;
const COMMAND_OBJECT_KEYS = new Set(["statusLine", "title"]);

type JsonValue = string | number | boolean | null | JsonObject | JsonValue[];
interface JsonObject {
  [key: string]: JsonValue;
}

interface SchemaNode {
  type?: string | string[];
  default?: JsonValue;
  deprecated?: boolean;
  description?: string;
  $ref?: string;
  anyOf?: SchemaNode[];
  oneOf?: SchemaNode[];
  properties?: Record<string, SchemaNode>;
}

interface SettingsSchema {
  properties: Record<string, SchemaNode>;
  $defs?: Record<string, SchemaNode>;
}

interface ClassifiedEntry {
  key: string;
  value: JsonValue;
  reason?: string;
  defaultValue?: JsonValue;
}

export interface Classification {
  custom: ClassifiedEntry[];
  redundant: ClassifiedEntry[];
  machineLocal: ClassifiedEntry[];
  deprecated: ClassifiedEntry[];
  unknown: ClassifiedEntry[];
}

interface CliOptions {
  command: "diff" | "export" | "merge" | "prune" | "help";
  basePath?: string;
  targetPath: string;
  schemaSource: string;
  writePath?: string;
  writeInPlace: boolean;
  dryRun: boolean;
}

// --- Entry point ---

async function main(): Promise<void> {
  const opts = parseArgs(Bun.argv.slice(2));
  if (opts.command === "help") {
    printHelp();
    return;
  }

  switch (opts.command) {
    case "diff": {
      const [schema, local] = await Promise.all([
        loadSchema(opts.schemaSource),
        readJsonObject(opts.targetPath),
      ]);
      printDiff(opts.targetPath, classifySettings({ settings: local, schema }));
      return;
    }
    case "export": {
      const [schema, local] = await Promise.all([
        loadSchema(opts.schemaSource),
        readJsonObject(opts.targetPath),
      ]);
      const { portable, strippedRules } = exportPortableSettings({ settings: local, schema });
      const formatted = `${JSON.stringify(portable, null, 2)}\n`;
      if (opts.writePath) {
        await writeAtomic(opts.writePath, formatted);
        console.error(`Wrote portable settings to ${opts.writePath}`);
      } else {
        process.stdout.write(formatted);
      }
      if (strippedRules.length > 0) {
        console.error(
          `Note: stripped ${strippedRules.length} machine-specific permission rule(s): ${strippedRules.join(", ")}`,
        );
      }
      return;
    }
    case "merge": {
      const basePath = opts.basePath;
      if (!basePath) {
        console.error("Error: merge requires <base-settings.json>");
        process.exit(1);
        return;
      }
      const [local, base] = await Promise.all([
        readJsonObject(opts.targetPath, { allowMissing: true }),
        readJsonObject(basePath),
      ]);
      const merged = mergeSettings({ local, base });
      const formatted = `${JSON.stringify(merged, null, 2)}\n`;
      if (opts.dryRun) {
        process.stdout.write(formatted);
      } else {
        await writeAtomic(opts.targetPath, formatted);
      }
      return;
    }
    case "prune": {
      const [schema, local] = await Promise.all([
        loadSchema(opts.schemaSource),
        readJsonObject(opts.targetPath),
      ]);
      const result = classifySettings({ settings: local, schema });
      const removableKeys = new Set([
        ...result.redundant.map((e) => e.key),
        ...result.deprecated.map((e) => e.key),
      ]);
      if (removableKeys.size === 0) {
        console.log("No redundant or deprecated keys found.");
        return;
      }
      const pruned: JsonObject = {};
      for (const [k, v] of Object.entries(local)) {
        if (!removableKeys.has(k)) pruned[k] = v;
      }
      console.log(`${opts.writeInPlace ? "Removing" : "Would remove"} ${removableKeys.size} key(s):`);
      for (const entry of [...result.redundant, ...result.deprecated]) {
        console.log(`  - ${entry.key}: ${entry.reason ?? "redundant"}`);
      }
      if (opts.writeInPlace) {
        await writeAtomic(opts.targetPath, `${JSON.stringify(pruned, null, 2)}\n`);
        console.log(`Updated ${opts.targetPath}`);
      } else {
        console.log("Re-run with --write to apply.");
      }
      return;
    }
  }
}

// --- Pure domain logic ---

export function classifySettings(params: {
  readonly settings: Readonly<JsonObject>;
  readonly schema: Readonly<SettingsSchema>;
}): Classification {
  const { settings, schema } = params;
  const result: Classification = {
    custom: [],
    redundant: [],
    machineLocal: [],
    deprecated: [],
    unknown: [],
  };

  for (const [key, value] of Object.entries(settings)) {
    if (key === "$schema") continue;

    const rawProp = schema.properties[key];
    if (!rawProp) {
      result.unknown.push({ key, value, reason: "not in settings schema" });
      continue;
    }

    if (rawProp.deprecated) {
      result.deprecated.push({
        key,
        value,
        reason: rawProp.description ?? "deprecated in schema",
      });
      continue;
    }

    if (MACHINE_LOCAL_KEYS.has(key)) {
      const summary = Array.isArray(value)
        ? `${value.length} item(s), kept local`
        : "machine/account-specific, kept local";
      result.machineLocal.push({ key, value, reason: summary });
      continue;
    }

    const redundantReason = detectRedundantReason({ key, value, node: rawProp, schema });
    if (redundantReason) {
      result.redundant.push({
        key,
        value,
        reason: redundantReason,
        defaultValue: rawProp.default,
      });
      continue;
    }

    result.custom.push({
      key,
      value,
      defaultValue: rawProp.default,
    });
  }

  return result;
}

export function exportPortableSettings(params: {
  readonly settings: Readonly<JsonObject>;
  readonly schema: Readonly<SettingsSchema>;
}): { portable: JsonObject; strippedRules: string[] } {
  const classified = classifySettings(params);
  const portable: JsonObject = {
    $schema: DEFAULT_SCHEMA_URL,
  };
  const strippedRules: string[] = [];

  for (const { key, value } of classified.custom) {
    if (key === "permissions" && isJsonObject(value)) {
      const cleaned = sanitizePermissions(value, strippedRules);
      if (Object.keys(cleaned).length > 0) {
        portable[key] = cleaned;
      }
      continue;
    }
    portable[key] = value;
  }

  return { portable, strippedRules };
}

export function mergeSettings(params: {
  readonly local: Readonly<JsonObject>;
  readonly base: Readonly<JsonObject>;
}): JsonObject {
  const { local, base } = params;
  const merged = deepMergeObjects(local, base);

  const localPerms = isJsonObject(local.permissions) ? local.permissions : undefined;
  const basePerms = isJsonObject(base.permissions) ? base.permissions : undefined;
  if (localPerms || basePerms) {
    const combinedPerms: JsonObject = deepMergeObjects(localPerms ?? {}, basePerms ?? {});
    for (const bucket of PERMISSION_BUCKETS) {
      const localList = asStringArray(localPerms?.[bucket]);
      const baseList = asStringArray(basePerms?.[bucket]);
      if (localList.length > 0 || baseList.length > 0) {
        combinedPerms[bucket] = dedupeStrings([...localList, ...baseList]);
      }
    }
    merged.permissions = combinedPerms;
  }

  return merged;
}

// --- Schema & redundancy helpers ---

function detectRedundantReason(params: {
  readonly key: string;
  readonly value: JsonValue;
  readonly node: SchemaNode;
  readonly schema: Readonly<SettingsSchema>;
}): string | undefined {
  const { key, value, node, schema } = params;

  if (node.default !== undefined && deepEqual(value, node.default)) {
    return `equals default (${JSON.stringify(node.default)})`;
  }

  if (COMMAND_OBJECT_KEYS.has(key)) {
    if (typeof value === "boolean") {
      return "deprecated boolean form (treated as empty object, no script runs)";
    }
    if (isJsonObject(value)) {
      const cmd = typeof value.command === "string" ? value.command.trim() : "";
      if (!cmd) return "no command configured (inactive default)";
    }
  }

  if (key === "permissions" && isJsonObject(value)) {
    const total = PERMISSION_BUCKETS.reduce(
      (acc, bucket) => acc + asStringArray(value[bucket]).length,
      0,
    );
    if (total === 0) return "all permission lists are empty";
  }

  if (isJsonObject(value)) {
    const resolved = resolveObjectNode(node, schema);
    if (resolved?.properties) {
      const entries = Object.entries(value);
      if (entries.length === 0) return "empty object";
      const allDefault = entries.every(([subKey, subVal]) => {
        const subSchema = resolved.properties?.[subKey];
        return subSchema?.default !== undefined && deepEqual(subVal, subSchema.default);
      });
      if (allDefault) return "all nested fields match schema defaults";
    }
  }

  return undefined;
}

function resolveObjectNode(
  node: SchemaNode,
  schema: Readonly<SettingsSchema>,
): SchemaNode | undefined {
  if (node.properties) return node;
  if (node.$ref) {
    const target = resolveRef(node.$ref, schema);
    return target ? resolveObjectNode(target, schema) : undefined;
  }
  const branches = node.anyOf ?? node.oneOf ?? [];
  for (const branch of branches) {
    const resolved = resolveObjectNode(branch, schema);
    if (resolved?.properties) return resolved;
  }
  return undefined;
}

function resolveRef(ref: string, schema: Readonly<SettingsSchema>): SchemaNode | undefined {
  const match = ref.match(/^#\/\$defs\/(.+)$/);
  if (!match) return undefined;
  return schema.$defs?.[match[1]];
}

function sanitizePermissions(perms: Readonly<JsonObject>, strippedOut: string[]): JsonObject {
  const cleaned: JsonObject = {};
  for (const bucket of PERMISSION_BUCKETS) {
    const rules = asStringArray(perms[bucket]);
    const portableRules: string[] = [];
    for (const rule of rules) {
      if (isMachineSpecificRule(rule)) {
        strippedOut.push(`${bucket}:${rule}`);
      } else {
        portableRules.push(rule);
      }
    }
    if (portableRules.length > 0) {
      cleaned[bucket] = portableRules;
    }
  }
  return cleaned;
}

function isMachineSpecificRule(rule: string): boolean {
  const home = homedir();
  return (
    rule.includes(home) ||
    /\/Users\/[^/]+/.test(rule) ||
    /\/home\/[^/]+/.test(rule) ||
    /[A-Za-z]:\\Users\\[^\\]+/.test(rule)
  );
}

// --- Pure JSON utilities ---

function deepMergeObjects(
  base: Readonly<JsonObject>,
  override: Readonly<JsonObject>,
): JsonObject {
  const out: JsonObject = { ...base };
  for (const [k, v] of Object.entries(override)) {
    const prev = out[k];
    out[k] = isJsonObject(prev) && isJsonObject(v) ? deepMergeObjects(prev, v) : v;
  }
  return out;
}

function deepEqual(a: JsonValue, b: JsonValue): boolean {
  if (a === b) return true;
  if (Array.isArray(a) && Array.isArray(b)) {
    return a.length === b.length && a.every((v, i) => deepEqual(v, b[i]));
  }
  if (isJsonObject(a) && isJsonObject(b)) {
    const ka = Object.keys(a);
    const kb = Object.keys(b);
    return ka.length === kb.length && ka.every((k) => k in b && deepEqual(a[k], b[k]));
  }
  return false;
}

function isJsonObject(v: unknown): v is JsonObject {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

function asStringArray(v: unknown): string[] {
  return Array.isArray(v) ? v.filter((item): item is string => typeof item === "string") : [];
}

function dedupeStrings(items: readonly string[]): string[] {
  return [...new Set(items)];
}

// --- CLI & IO ---

function parseArgs(argv: readonly string[]): CliOptions {
  const opts: CliOptions = {
    command: "diff",
    targetPath: DEFAULT_TARGET_PATH,
    schemaSource: DEFAULT_SCHEMA_URL,
    writeInPlace: false,
    dryRun: false,
  };

  const positional: string[] = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "-h" || arg === "--help") {
      opts.command = "help";
      return opts;
    }
    if (arg === "--target" && argv[i + 1]) {
      opts.targetPath = expandTilde(argv[++i]);
    } else if (arg === "--schema" && argv[i + 1]) {
      opts.schemaSource = expandTilde(argv[++i]);
    } else if (arg === "--write") {
      const next = argv[i + 1];
      if (next && !next.startsWith("-")) {
        opts.writePath = expandTilde(argv[++i]);
      } else {
        opts.writeInPlace = true;
      }
    } else if (arg === "--dry-run") {
      opts.dryRun = true;
    } else {
      positional.push(arg);
    }
  }

  const [cmd, second] = positional;
  if (cmd === "diff" || cmd === "export" || cmd === "merge" || cmd === "prune") {
    opts.command = cmd;
    if (cmd === "merge" && second) opts.basePath = expandTilde(second);
  } else if (cmd) {
    console.error(`Unknown command: ${cmd}`);
    printHelp();
    process.exit(1);
  }

  return opts;
}

function expandTilde(p: string): string {
  return p.startsWith("~/") ? resolve(homedir(), p.slice(2)) : p;
}

async function loadSchema(source: string): Promise<SettingsSchema> {
  if (/^https?:\/\//.test(source)) {
    const res = await fetch(source);
    if (!res.ok) throw new Error(`Failed to fetch schema ${source}: ${res.status}`);
    return (await res.json()) as SettingsSchema;
  }
  return (await Bun.file(source).json()) as SettingsSchema;
}

async function readJsonObject(
  path: string,
  options?: { allowMissing?: boolean },
): Promise<JsonObject> {
  const file = Bun.file(path);
  if (!(await file.exists())) {
    if (options?.allowMissing) return {};
    throw new Error(`Settings file not found: ${path}`);
  }
  const text = (await file.text()).trim();
  if (!text) return {};
  const parsed: unknown = JSON.parse(text);
  if (!isJsonObject(parsed)) throw new Error(`Expected JSON object in ${path}`);
  return parsed;
}

async function writeAtomic(path: string, content: string): Promise<void> {
  await mkdir(dirname(path), { recursive: true });
  const tmpPath = `${path}.tmp.${process.pid}`;
  await Bun.write(tmpPath, content);
  await rename(tmpPath, path);
}

function printDiff(targetPath: string, c: Classification): void {
  console.log(`Inspecting ${targetPath}\n`);

  console.log(`=== Custom (non-default) (${c.custom.length}) ===`);
  if (c.custom.length === 0) {
    console.log("  (none)");
  } else {
    for (const entry of c.custom) {
      const defLabel =
        entry.defaultValue !== undefined ? JSON.stringify(entry.defaultValue) : "unset";
      const inline = JSON.stringify(entry.value);
      if (isJsonObject(entry.value) && inline.length > 100) {
        console.log(`  ${entry.key}:  (default: ${defLabel})`);
        for (const [subKey, subVal] of Object.entries(entry.value)) {
          if (Array.isArray(subVal)) {
            console.log(`    ${subKey} (${subVal.length}):`);
            for (const item of subVal) {
              console.log(`      - ${JSON.stringify(item)}`);
            }
          } else {
            console.log(`    ${subKey}: ${JSON.stringify(subVal)}`);
          }
        }
      } else {
        console.log(`  ${entry.key}: ${inline}  (default: ${defLabel})`);
      }
    }
  }

  console.log(`\n=== Redundant (equals default / inactive) (${c.redundant.length}) ===`);
  if (c.redundant.length === 0) {
    console.log("  (none)");
  } else {
    for (const entry of c.redundant) {
      console.log(`  ${entry.key}: ${formatValue(entry.value)}  [${entry.reason}]`);
    }
  }

  if (c.deprecated.length > 0) {
    console.log(`\n=== Deprecated (${c.deprecated.length}) ===`);
    for (const entry of c.deprecated) {
      console.log(`  ${entry.key}: ${formatValue(entry.value)}  [${entry.reason}]`);
    }
  }

  console.log(`\n=== Machine-local (excluded from dotfiles) (${c.machineLocal.length}) ===`);
  if (c.machineLocal.length === 0) {
    console.log("  (none)");
  } else {
    for (const entry of c.machineLocal) {
      console.log(`  ${entry.key}: ${entry.reason}`);
    }
  }

  if (c.unknown.length > 0) {
    console.log(`\n=== Unknown (not in schema) (${c.unknown.length}) ===`);
    for (const entry of c.unknown) {
      console.log(`  ${entry.key}: ${formatValue(entry.value)}`);
    }
  }
}

function formatValue(v: JsonValue): string {
  const s = JSON.stringify(v);
  return s.length > 120 ? `${s.slice(0, 117)}...` : s;
}

function printHelp(): void {
  console.log(`Usage: agy-settings.ts <command> [options]

Commands:
  diff                    Compare local settings.json against official schema defaults (default)
  export                  Print sanitized portable base settings JSON (no trustedWorkspaces/local paths)
  merge <base.json>       Merge portable base settings into local settings.json (unions permissions arrays)
  prune                   Show redundant/deprecated keys (pass --write to remove them from target)

Options:
  --target <path>         Local settings path (default: ~/.gemini/antigravity-cli/settings.json)
  --schema <url|path>     Schema URL or local JSON path (default: ${DEFAULT_SCHEMA_URL})
  --write [<path>]        Write output (for export: output file; for prune: update target in place)
  --dry-run               Print merged result to stdout without modifying target (merge only)
  -h, --help              Show this help
`);
}

if (import.meta.main) {
  await main();
}
