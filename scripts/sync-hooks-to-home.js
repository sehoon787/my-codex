#!/usr/bin/env node
// Register selected my-codex hooks in another CODEX_HOME's hooks.json (for
// example an Orca account home whose hooks/ links to ~/.codex/hooks). Only
// entries whose command contains <match> and is not registered yet are added,
// as new groups appended at the END of each event: Codex trusts hooks by
// group index, so existing entries must keep their positions. A backup of the
// original is kept once as hooks.json.bak-my-codex.
// Usage: node scripts/sync-hooks-to-home.js <home> <source hooks.json> <match>
'use strict';
const fs = require('fs'), path = require('path');

const [home, sourceFile, match] = process.argv.slice(2);
if (!home || !sourceFile || !match) {
  console.error('usage: sync-hooks-to-home.js <home> <source hooks.json> <match>');
  process.exit(2);
}
const target = path.join(home, 'hooks.json');
const source = JSON.parse(fs.readFileSync(sourceFile, 'utf8'));
const dest = JSON.parse(fs.readFileSync(target, 'utf8'));
const commandsIn = (groups) => new Set(groups.flatMap((g) => (g.hooks || []).map((h) => h.command)));

let added = 0;
for (const [event, groups] of Object.entries(source.hooks || {})) {
  const known = commandsIn((dest.hooks && dest.hooks[event]) || []);
  for (const group of groups) {
    const hooks = (group.hooks || []).filter((h) => h.command && h.command.includes(match) && !known.has(h.command));
    if (!hooks.length) continue;
    dest.hooks = dest.hooks || {};
    dest.hooks[event] = [...(dest.hooks[event] || []), { ...group, hooks }];
    added += hooks.length;
  }
}
if (added) {
  const backup = `${target}.bak-my-codex`;
  if (!fs.existsSync(backup)) fs.copyFileSync(target, backup);
  fs.writeFileSync(target, JSON.stringify(dest, null, 2) + '\n');
}
console.log(`${target}: ${added} hook(s) added`);
