#!/usr/bin/env node
// Tests for scripts/sync-hooks-to-home.js. `node tests/sync-hooks-to-home.test.js`
'use strict';
const fs = require('fs'), os = require('os'), path = require('path'), cp = require('child_process');
const SCRIPT = path.resolve(__dirname, '..', 'scripts', 'sync-hooks-to-home.js');
const SOURCE = path.resolve(__dirname, '..', 'hooks', 'hooks.json');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'sync-hooks-test-'));
process.on('exit', () => fs.rmSync(tmp, { recursive: true, force: true }));

const results = [];
function check(name, ok) { console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}`); results.push(ok); }
const group = (command) => ({ hooks: [{ type: 'command', command }] });
const existing = { hooks: { PreToolUse: [group('orca-pre')], Stop: [group('orca-stop')] } };
fs.writeFileSync(path.join(tmp, 'hooks.json'), JSON.stringify(existing));
const run = () => cp.spawnSync('node', [SCRIPT, tmp, SOURCE, 'agent-budget-guard'], { encoding: 'utf8' });
const read = () => JSON.parse(fs.readFileSync(path.join(tmp, 'hooks.json'), 'utf8'));

check('first run exits 0', run().status === 0);
const after = read();
const mine = (g) => g.hooks.some((h) => h.command.includes('agent-budget-guard'));
check('existing groups keep their positions', after.hooks.PreToolUse[0].hooks[0].command === 'orca-pre' && after.hooks.Stop.length === 1);
check('three agent-budget hooks appended at the end', ['PreToolUse', 'PostToolUse', 'UserPromptSubmit'].every((e) => mine(after.hooks[e][after.hooks[e].length - 1])) && JSON.stringify(after).split('agent-budget-guard').length - 1 === 3);
check('other my-codex hooks are not added', !after.hooks.Stop.some((g) => g.hooks.some((h) => /advisor-gate/.test(h.command))));
check('backup of the original kept', JSON.stringify(JSON.parse(fs.readFileSync(path.join(tmp, 'hooks.json.bak-my-codex'), 'utf8'))) === JSON.stringify(existing));
const before = fs.readFileSync(path.join(tmp, 'hooks.json'), 'utf8');
run();
check('second run is idempotent', fs.readFileSync(path.join(tmp, 'hooks.json'), 'utf8') === before);
check('missing hooks.json fails without writing', cp.spawnSync('node', [SCRIPT, path.join(tmp, 'nope'), SOURCE, 'x'], { encoding: 'utf8' }).status !== 0);

process.exit(results.every(Boolean) ? 0 : 1);
