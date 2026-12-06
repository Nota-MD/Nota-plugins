#!/usr/bin/env node

import fs from "node:fs";
import path from "node:path";

const roots = process.argv.slice(2).filter((value) => !value.startsWith("-"));
const scanRoots = roots.length > 0 ? roots : ["plugins", "tools", "examples"];
const extensions = new Set([".lua", ".mjs", ".js"]);
const ignored = new Set([".git", "dist", "node_modules", "release"]);
const generic = new Set([
  "boundary",
  "data",
  "deep",
  "description",
  "give",
  "item",
  "main",
  "middle",
  "need",
  "number",
  "old",
  "one",
  "page",
  "package",
  "passive",
  "point",
  "record",
  "return",
  "segment",
  "service",
  "static",
  "store",
  "table",
  "thread",
  "two",
  "walk",
  "word",
]);
const phrases = [
  "active_thread",
  "boundary_segment",
  "call_point",
  "cold_missing",
  "convert_main",
  "give_out",
  "need_zan",
  "not_is",
  "number_description",
  "service_only",
  "static_package",
  "take_out",
  "upper_thread",
  "walk_deep",
  "width_thread",
  "word_data",
];

function collect(directory, files = []) {
  if (!fs.existsSync(directory)) return files;
  for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
    const file = path.join(directory, entry.name);
    if (entry.isDirectory()) {
      if (!ignored.has(entry.name)) collect(file, files);
    } else if (extensions.has(path.extname(entry.name))) {
      files.push(file);
    }
  }
  return files;
}

function mask(source) {
  return source
    .replace(/--\[(=*)\[[\s\S]*?\]\1\]/g, "")
    .replace(/--[^\n]*/g, "")
    .replace(/\/\*[\s\S]*?\*\//g, "")
    .replace(/\/\/[^\n]*/g, "")
    .replace(/"(?:\\.|[^"\\])*"/g, '""')
    .replace(/'(?:\\.|[^'\\])*'/g, "''");
}

function parts(identifier) {
  return identifier
    .replace(/([a-z0-9])([A-Z])/g, "$1_$2")
    .replaceAll(".", "_")
    .toLowerCase()
    .split("_")
    .filter(Boolean);
}

function reason(identifier) {
  const normalized = parts(identifier).join("_");
  const phrase = phrases.find((value) => normalized.includes(value));
  if (phrase) return `literal-translation phrase: ${phrase}`;
  const words = parts(identifier);
  const repeated = words.find(
    (word, index) => index > 0 && word === words[index - 1],
  );
  if (repeated) return `repeated component: ${repeated}`;
  if (
    words.length >= 5 &&
    words.filter((word) => generic.has(word)).length >= 3
  ) {
    return "multiple generic translation tokens";
  }
  return "";
}

const findings = [];
for (const file of scanRoots.flatMap((root) => collect(root))) {
  const source = fs.readFileSync(file, "utf8");
  const masked = mask(source);
  const patterns = [
    /\bfunction\s+([A-Za-z_][A-Za-z0-9_.]*)/g,
    /\blocal\s+([A-Za-z_][A-Za-z0-9_]*)\s*=/g,
    /\b(?:const|let|var|function)\s+([A-Za-z_$][A-Za-z0-9_$]*)/g,
  ];
  const seen = new Set();
  for (const pattern of patterns) {
    for (const match of masked.matchAll(pattern)) {
      const identifier = match[1];
      if (!identifier || seen.has(identifier)) continue;
      const why = reason(identifier);
      if (!why) continue;
      seen.add(identifier);
      const line = masked.slice(0, match.index ?? 0).split("\n").length;
      findings.push({ file, line, identifier, reason: why });
    }
  }
}

for (const finding of findings) {
  console.log(
    `${finding.file}:${finding.line}: ${finding.identifier} (${finding.reason})`,
  );
}
console.log(
  JSON.stringify({
    scope: scanRoots,
    filesScanned: scanRoots.flatMap((root) => collect(root)).length,
    candidates: findings.length,
  }),
);
if (findings.length > 0) process.exitCode = 1;
