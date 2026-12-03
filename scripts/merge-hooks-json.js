#!/usr/bin/env node
// Install my-codex's hooks.json into an existing one without dropping hook
// groups other tools added (for example Orca's). A group is my-codex-owned when
// any of its commands appears in the source, in the ownership record of the
// previous install, or runs a /.codex/hooks/ script my-codex ships (a file in
// the source hooks.json's directory); every other group is foreign. Codex trusts hooks by group index, so per event foreign groups keep
// their positions, owned slots are refilled in order by the source groups, any
// source groups left over are appended at the end, and owned slots left over
// are dropped. The original is backed up once as hooks.json.bak-my-codex.
// Known limit: when the source drops owned groups, later foreign groups move up.
// Usage: node scripts/merge-hooks-json.js <target hooks.json> <source hooks.json> [ownership record]
'use strict';
const fs = require('fs'), path = require('path');

const commandsOf = (groups) => (groups || []).flatMap((g) => (g.hooks || []).map((h) => h.command));
const HOOK_SCRIPT = /\/\.codex\/hooks\/([^/"'\s\\]+)/g;

// Write through a temp file next to the real target, so a symlinked
// hooks.json stays a link and a crash never leaves a half-written file.
function writeAtomic(target, text) {
  let real = target;
  try { real = fs.realpathSync(target); } catch { /* not there yet */ }
  const tmp = path.join(path.dirname(real), `.${path.basename(real)}.tmp-${process.pid}`);
  fs.writeFileSync(tmp, text);
  if (fs.existsSync(real)) fs.chmodSync(tmp, fs.statSync(real).mode);
  fs.renameSync(tmp, real);
}

function readRecordCommands(recordFile) {
  if (!recordFile || !fs.existsSync(recordFile)) return [];
  try {
    const record = JSON.parse(fs.readFileSync(recordFile, 'utf8'));
    return Object.values(record.hooks || {}).flatMap(commandsOf);
  } catch {
    return [];
  }
}

function mergeHooks(existing, source, ownedCommands, shippedScripts) {
  const isOwned = (group) => commandsOf([group]).some((c) => typeof c === 'string'
    && (ownedCommands.has(c) || [...c.matchAll(HOOK_SCRIPT)].some((m) => shippedScripts.has(m[1]))));
  const sourceHooks = source.hooks || {};
  const existingHooks = existing.hooks || {};
  const hooks = {};
  for (const [event, groups] of Object.entries(existingHooks)) {
    const incoming = sourceHooks[event] || [];
    let next = 0;
    const merged = [];
    for (const group of groups) {
      if (!isOwned(group)) merged.push(group);
      else if (next < incoming.length) merged.push(incoming[next++]);
    }
    merged.push(...incoming.slice(next));
    if (merged.length) hooks[event] = merged;
  }
  for (const [event, groups] of Object.entries(sourceHooks)) {
    if (!(event in existingHooks)) hooks[event] = groups;
  }
  return { ...existing, hooks };
}

function installHooksJson(target, sourceFile, recordFile) {
  const sourceText = fs.readFileSync(sourceFile, 'utf8');
  const source = JSON.parse(sourceText);
  if (!fs.existsSync(target)) {
    writeAtomic(target, sourceText);
    return `${target}: installed`;
  }
  let existing;
  try {
    existing = JSON.parse(fs.readFileSync(target, 'utf8'));
    if (!existing || typeof existing !== 'object' || Array.isArray(existing)) throw new Error('not a JSON object');
  } catch (err) {
    fs.copyFileSync(target, `${target}.bak-my-codex-invalid`);
    writeAtomic(target, sourceText);
    return `WARNING: ${target} could not be parsed (${err.message}); kept it as ${target}.bak-my-codex-invalid and installed a fresh copy`;
  }
  const owned = new Set([...Object.values(source.hooks || {}).flatMap(commandsOf), ...readRecordCommands(recordFile)]);
  const shipped = new Set(fs.readdirSync(path.dirname(sourceFile)));
  const merged = mergeHooks(existing, source, owned, shipped);
  if (JSON.stringify(merged) === JSON.stringify(existing)) return `${target}: up to date`;
  const backup = `${target}.bak-my-codex`;
  if (!fs.existsSync(backup)) fs.copyFileSync(target, backup);
  writeAtomic(target, JSON.stringify(merged, null, 2) + '\n');
  return `${target}: merged`;
}

module.exports = { mergeHooks, installHooksJson };

if (require.main === module) {
  const [target, sourceFile, recordFile] = process.argv.slice(2);
  if (!target || !sourceFile) {
    console.error('usage: merge-hooks-json.js <target hooks.json> <source hooks.json> [ownership record]');
    process.exit(2);
  }
  console.log(installHooksJson(target, sourceFile, recordFile));
}
