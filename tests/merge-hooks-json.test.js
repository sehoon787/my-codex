#!/usr/bin/env node
// Tests for scripts/merge-hooks-json.js. `node tests/merge-hooks-json.test.js`
'use strict';
const fs = require('fs'), os = require('os'), path = require('path'), cp = require('child_process');
const SCRIPT = path.resolve(__dirname, '..', 'scripts', 'merge-hooks-json.js');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'merge-hooks-json-test-'));
process.on('exit', () => fs.rmSync(tmp, { recursive: true, force: true }));

const results = [];
function check(name, ok) { console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}`); results.push(ok); }
const group = (command, matcher) => ({ ...(matcher ? { matcher } : {}), hooks: [{ type: 'command', command }] });
const mine = (name) => group(`node "$HOME/.codex/hooks/${name}.js"`);
const inline = group('node -e "inline-v1"', 'Edit|Write');
const orca = (event) => group(`: orca-agent-hook-form=1; orca-hook ${event}`);

let n = 0;
function setup(existing) {
  const dir = path.join(tmp, String(n++));
  fs.mkdirSync(dir);
  if (existing !== undefined) fs.writeFileSync(path.join(dir, 'hooks.json'), typeof existing === 'string' ? existing : JSON.stringify(existing, null, 2) + '\n');
  return dir;
}
function run(dir, source, record) {
  fs.writeFileSync(path.join(dir, 'source.json'), JSON.stringify(source, null, 2) + '\n');
  const args = [SCRIPT, path.join(dir, 'hooks.json'), path.join(dir, 'source.json')];
  if (record) { fs.writeFileSync(path.join(dir, 'record.json'), JSON.stringify(record)); args.push(path.join(dir, 'record.json')); }
  return cp.spawnSync('node', args, { encoding: 'utf8' });
}
const read = (dir, file = 'hooks.json') => fs.readFileSync(path.join(dir, file), 'utf8');
const json = (dir) => JSON.parse(read(dir));
const commands = (groups) => groups.map((g) => g.hooks[0].command);

const source = { hooks: {
  SessionStart: [group('bash "$HOME/.codex/hooks/session-start.sh"')],
  PreToolUse: [inline, mine('agent-budget-guard')],
  Stop: [mine('stop-a'), mine('stop-b')],
} };

// 1. Fresh install: a plain copy of the source.
{
  const dir = setup();
  const r = run(dir, source);
  check('fresh install exits 0', r.status === 0);
  check('fresh install copies the source byte for byte', read(dir) === read(dir, 'source.json'));
  check('fresh install keeps no backup', !fs.existsSync(path.join(dir, 'hooks.json.bak-my-codex')));
}

// 2. Orca-style foreign groups keep their exact indices; foreign-only events survive.
{
  const existing = { hooks: {
    SessionStart: [group('bash "$HOME/.codex/hooks/session-start.sh"'), orca('SessionStart')],
    PreToolUse: [inline, orca('PreToolUse'), mine('agent-budget-guard')],
    Stop: [mine('stop-a'), orca('Stop'), mine('stop-b')],
    PermissionRequest: [orca('PermissionRequest')],
    Interrupt: [orca('Interrupt')],
  } };
  const dir = setup(existing);
  const r = run(dir, source);
  const after = json(dir);
  check('merge exits 0', r.status === 0);
  check('unchanged install leaves the file untouched', JSON.stringify(after) === JSON.stringify(existing) && !fs.existsSync(path.join(dir, 'hooks.json.bak-my-codex')));
  check('foreign groups keep their indices', after.hooks.SessionStart[1].hooks[0].command.includes('orca')
    && after.hooks.PreToolUse[1].hooks[0].command.includes('orca') && after.hooks.Stop[1].hooks[0].command.includes('orca'));
  check('foreign-only events preserved', JSON.stringify(after.hooks.PermissionRequest) === JSON.stringify(existing.hooks.PermissionRequest)
    && JSON.stringify(after.hooks.Interrupt) === JSON.stringify(existing.hooks.Interrupt));
}

// 3. Upgrade: an owned command changed, one group added, one event added.
{
  const existing = { hooks: {
    PreToolUse: [inline, orca('PreToolUse'), mine('agent-budget-guard')],
    Stop: [group('node "$HOME/.codex/hooks/stop-old.js" --v1'), orca('Stop'), mine('stop-b')],
    PermissionRequest: [orca('PermissionRequest')],
  } };
  const upgraded = { hooks: {
    PreToolUse: [group('node -e "inline-v2"', 'Edit|Write'), mine('agent-budget-guard')],
    Stop: [mine('stop-a'), mine('stop-b'), mine('stop-c')],
    PostCompact: [mine('compact')],
  } };
  const dir = setup(existing);
  const before = read(dir);
  // The inline v1 command is neither in the new source nor under /.codex/hooks/:
  // only the ownership record of the previous install identifies it.
  const r = run(dir, upgraded, { hooks: { PreToolUse: [inline] } });
  const after = json(dir);
  check('upgrade exits 0', r.status === 0);
  check('changed owned commands replaced in place', JSON.stringify(commands(after.hooks.PreToolUse)) === JSON.stringify(['node -e "inline-v2"', ': orca-agent-hook-form=1; orca-hook PreToolUse', 'node "$HOME/.codex/hooks/agent-budget-guard.js"']));
  check('no duplicates; extra source group appended at the end', JSON.stringify(commands(after.hooks.Stop)) === JSON.stringify([
    'node "$HOME/.codex/hooks/stop-a.js"', ': orca-agent-hook-form=1; orca-hook Stop', 'node "$HOME/.codex/hooks/stop-b.js"', 'node "$HOME/.codex/hooks/stop-c.js"']));
  check('source-only event added', after.hooks.PostCompact && after.hooks.PostCompact.length === 1);
  check('foreign-only event preserved on upgrade', JSON.stringify(after.hooks.PermissionRequest) === JSON.stringify(existing.hooks.PermissionRequest));
  check('one-time backup holds the original', read(dir, 'hooks.json.bak-my-codex') === before);
  check('written as JSON with 2-space indent and trailing newline', read(dir) === JSON.stringify(after, null, 2) + '\n');
  const second = read(dir);
  const r2 = run(dir, upgraded, upgraded);
  check('second run is idempotent', r2.status === 0 && read(dir) === second && /up to date/.test(r2.stdout));
  check('backup is not overwritten later', read(dir, 'hooks.json.bak-my-codex') === before);
}

// 4. Owned groups the source no longer has are dropped; foreign ones stay.
{
  const dir = setup({ hooks: { Stop: [mine('gone'), orca('Stop')], SubagentStop: [mine('gone-too')] } });
  run(dir, source);
  const after = json(dir);
  check('stale owned slots dropped', JSON.stringify(commands(after.hooks.Stop)) === JSON.stringify([
    'node "$HOME/.codex/hooks/stop-a.js"', ': orca-agent-hook-form=1; orca-hook Stop', 'node "$HOME/.codex/hooks/stop-b.js"']));
  check('event left with no groups is removed', !('SubagentStop' in after.hooks));
}

// 5. Unparseable hooks.json is kept aside, not destroyed.
{
  const dir = setup('{ not json');
  const r = run(dir, source);
  check('invalid JSON exits 0', r.status === 0);
  check('invalid JSON prints a WARNING', /^WARNING:/m.test(r.stdout));
  check('invalid original kept as .bak-my-codex-invalid', read(dir, 'hooks.json.bak-my-codex-invalid') === '{ not json');
  check('source installed after invalid JSON', read(dir) === read(dir, 'source.json'));
}

process.exit(results.every(Boolean) ? 0 : 1);
