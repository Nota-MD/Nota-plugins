#!/usr/bin/env node

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const args = process.argv.slice(2);
const hostArgument = args.indexOf("--host-repo");
const explicitHost = hostArgument >= 0 ? args[hostArgument + 1] : process.env.NOTA_HOST_REPO;
const hostCandidates = explicitHost
  ? [explicitHost]
  : [
      path.join(repoRoot, "..", "Nota-fresh"),
      path.join(repoRoot, "..", "Nota"),
    ];
const hostRepo = hostCandidates
  .map((candidate) => path.resolve(repoRoot, candidate))
  .find((candidate) => fs.existsSync(path.join(candidate, "src-tauri", "src", "plugin", "manifest.rs")));

if (!hostRepo) {
  console.error("Metadata sync failed: Nota host repository was not found.");
  console.error("Pass --host-repo <path> or set NOTA_HOST_REPO.");
  process.exit(2);
}

function read(relative) {
  return fs.readFileSync(path.join(repoRoot, relative), "utf8");
}

function readJson(relative) {
  return JSON.parse(read(relative));
}

function pluginManifest(file) {
  const values = {};
  let inPlugin = false;
  for (const raw of read(file).split(/\r?\n/)) {
    const line = raw.trim();
    if (line.startsWith("[")) {
      inPlugin = line === "[plugin]";
      continue;
    }
    if (!inPlugin) continue;
    const match = /^(id|version|api)\s*=\s*"([^"]+)"/.exec(line);
    if (match) values[match[1]] = match[2];
  }
  return values;
}

function apiParts(version) {
  const match = /^v(\d+)\.(\d+)$/.exec(version ?? "");
  if (!match) return null;
  return { major: Number(match[1]), minor: Number(match[2]) };
}

function supports(host, requested) {
  const left = apiParts(host);
  const right = apiParts(requested);
  return Boolean(left && right && left.major === right.major && right.minor <= left.minor);
}

function hostApiMetadata() {
  const source = fs.readFileSync(
    path.join(hostRepo, "src-tauri", "src", "plugin", "manifest.rs"),
    "utf8",
  );
  const match = /NOTA_PLUGIN_API_VERSION[^=]*=\s*PluginApiVersion::new\((\d+),\s*(\d+)\)/
    .exec(source);
  if (!match) throw new Error("Could not read NOTA_PLUGIN_API_VERSION from the host");
  const introduced = /NOTA_PLUGIN_API_INTRODUCED_VERSION[^=]*=\s*"([^"]+)"/.exec(source);
  if (!introduced) {
    throw new Error("Could not read NOTA_PLUGIN_API_INTRODUCED_VERSION from the host");
  }
  return {
    api: `v${match[1]}.${match[2]}`,
    introduced: introduced[1],
  };
}

const errors = [];
const fail = (message) => errors.push(message);
const host = hostApiMetadata();
const hostApi = host.api;
const compatibility = readJson("compatibility.json");
const latest = readJson("latest.json");

if (compatibility?.host?.api !== hostApi) {
  fail(`compatibility.host.api=${compatibility?.host?.api} but host=${hostApi}`);
}
if (compatibility?.host?.minimum !== host.introduced) {
  fail(
    `compatibility.host.minimum=${compatibility?.host?.minimum} but host introduced ${hostApi} in ${host.introduced}`,
  );
}
if (latest?.host_api !== hostApi) {
  fail(`latest.host_api=${latest?.host_api} but host=${hostApi}`);
}
if (latest?.host_minimum !== host.introduced) {
  fail(`latest.host_minimum=${latest?.host_minimum} but host=${host.introduced}`);
}
if (!compatibility.plugin_api || typeof compatibility.plugin_api !== "object") {
  fail("compatibility.plugin_api is missing");
}

const manifestIds = fs
  .readdirSync(path.join(repoRoot, "plugins"), { withFileTypes: true })
  .filter((entry) => entry.isDirectory())
  .map((entry) => `plugins/${entry.name}/plugin.toml`)
  .filter((file) => fs.existsSync(path.join(repoRoot, file)))
  .map((file) => ({ file, meta: pluginManifest(file) }))
  .filter(({ meta }) => meta.id);

const latestById = new Map((latest.plugins ?? []).map((plugin) => [plugin.id, plugin]));
const manifestIdSet = new Set(manifestIds.map(({ meta }) => meta.id));

for (const id of Object.keys(compatibility.plugins ?? {})) {
  if (!manifestIdSet.has(id)) fail(`compatibility.plugins contains missing manifest ${id}`);
}
for (const id of Object.keys(compatibility.plugin_api ?? {})) {
  if (!manifestIdSet.has(id)) fail(`compatibility.plugin_api contains missing manifest ${id}`);
}
for (const id of latestById.keys()) {
  if (!manifestIdSet.has(id)) fail(`latest.json contains missing manifest ${id}`);
}

for (const { file, meta } of manifestIds) {
  if (!apiParts(meta.api)) fail(`${file}: invalid api ${meta.api}`);
  else if (!supports(hostApi, meta.api)) {
    fail(`${file}: api ${meta.api} is not supported by host ${hostApi}`);
  }

  if (compatibility.plugins?.[meta.id] !== meta.version) {
    fail(
      `${meta.id}: compatibility version=${compatibility.plugins?.[meta.id]} but manifest=${meta.version}`,
    );
  }
  if (compatibility.plugin_api?.[meta.id] !== meta.api) {
    fail(
      `${meta.id}: compatibility api=${compatibility.plugin_api?.[meta.id]} but manifest=${meta.api}`,
    );
  }

  const published = latestById.get(meta.id);
  if (!published) {
    fail(`${meta.id}: missing from latest.json`);
    continue;
  }
  if (published.version !== meta.version) {
    fail(`${meta.id}: latest version=${published.version} but manifest=${meta.version}`);
  }
  if (published.api !== meta.api) {
    fail(`${meta.id}: latest api=${published.api} but manifest=${meta.api}`);
  }
}

const hostDocs = [
  "docs/02-modules.md",
  "docs/03-data-structures.md",
  "docs/11-writing-a-plugin.md",
  "docs/13-lua-api.md",
];
for (const relative of hostDocs) {
  const file = path.join(hostRepo, relative);
  if (!fs.existsSync(file)) continue;
  if (!fs.readFileSync(file, "utf8").includes(hostApi)) {
    fail(`${relative} does not mention current host API ${hostApi}`);
  }
}

const rows = manifestIds.map(({ meta }) => ({
  id: meta.id,
  version: meta.version,
  api: meta.api,
}));
console.table(rows);
console.log(JSON.stringify({
  hostApi,
  hostMinimum: host.introduced,
  hostRepo: path.relative(repoRoot, hostRepo) || ".",
  plugins: rows.length,
  errors: errors.length,
}));

if (errors.length) {
  for (const error of errors) console.error(`FAIL ${error}`);
  process.exit(1);
}

console.log("Metadata is synchronized across host, manifests, compatibility.json, latest.json and API docs.");
