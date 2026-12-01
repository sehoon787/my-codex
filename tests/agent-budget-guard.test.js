#!/usr/bin/env node
// Tests for hooks/agent-budget-guard.js. Rollouts and the state dir are
// synthetic and live under a temp TMPDIR. `node tests/agent-budget-guard.test.js`
'use strict';
const fs = require('fs'), os = require('os'), path = require('path'), cp = require('child_process');
const GUARD = path.resolve(__dirname, '..', 'hooks', 'agent-budget-guard.js');

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'budget-guard-test-'));
process.env.TMPDIR = tmp; // os.tmpdir() follows TMPDIR, so state stays in the sandbox
process.on('exit', () => fs.rmSync(tmp, { recursive: true, force: true }));
const guard = require(GUARD);

const results = [];
function check(name, ok) { console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}`); results.push(ok); }

const meta = (iso, sid) => JSON.stringify({ timestamp: iso, type: 'session_meta', payload: { session_id: sid } });
const tokens = (n) => JSON.stringify({ type: 'event_msg', payload: { type: 'token_count', info: { last_token_usage: { input_tokens: n } } } });
let seq = 0;
function rollout(startIso, counts, sid) {
  const file = path.join(tmp, `rollout-${seq++}.jsonl`);
  fs.writeFileSync(file, [meta(startIso, sid), ...counts.map(tokens)].join('\n') + '\n');
  return file;
}
// Rollout whose token lines carry timestamps `gaps` minutes apart, starting at startIso.
function timedRollout(startIso, gaps, sid) {
  const file = path.join(tmp, `rollout-${seq++}.jsonl`);
  let t = Date.parse(startIso);
  const lines = [meta(startIso, sid)];
  for (const g of gaps) { t += g * 60000; lines.push(JSON.stringify({ ...JSON.parse(tokens(1)), timestamp: new Date(t).toISOString() })); }
  fs.writeFileSync(file, lines.join('\n') + '\n');
  return file;
}
function withEnv(env, fn) {
  const saved = {};
  for (const k of Object.keys(env)) { saved[k] = process.env[k]; process.env[k] = env[k]; }
  try { return fn(); } finally { for (const k of Object.keys(env)) { if (saved[k] === undefined) delete process.env[k]; else process.env[k] = saved[k]; } }
}
const now = Date.parse('2026-12-01T12:00:00Z');
const fresh = '2026-12-01T11:50:00Z';
const old = '2026-12-01T09:00:00Z';
const parsed = (s) => (s ? JSON.parse(s).hookSpecificOutput : null);
const agentIn = (file, id, extra) => ({ agent_id: id, session_id: 'sub', transcript_path: file, tool_name: 'exec', tool_input: { cmd: 'x'.repeat(200) }, ...extra });

// Agent side
check('under budget: silent', guard.guardAgent(agentIn(rollout(fresh, [1000], 'S1'), 'u1'), now) === '');
const over = rollout(fresh, [9000000, 9000000], 'S2');
const first = parsed(guard.guardAgent(agentIn(over, 'a1'), now));
check('soft over budget: no deny, nudges with handoff path', first && !first.permissionDecision && /handoff file/.test(first.additionalContext) && /agent-handoff\/a1\.md/.test(first.additionalContext));
check('nudge only once', guard.guardAgent(agentIn(over, 'a1'), now) === '');
const rec = JSON.parse(fs.readFileSync(path.join(tmp, 'my-codex-agent-budget', 'S2', 'a1.json'), 'utf8'));
check('state records tokens, minutes, calls and truncated recent calls', rec.tokens === 18000000 && rec.calls === 2 && rec.recent.length === 2 && rec.recent[0].length <= 85);
check('age over soft budget records without deny', (() => { const o = parsed(guard.guardAgent(agentIn(timedRollout(old, Array(24).fill(4), 'S3'), 'a3'), now)); return o && !o.permissionDecision; })());
check('no hard deny unless the cap is set', withEnv({ MY_CODEX_AGENT_HARD_BUDGET: '' }, () => !(parsed(guard.guardAgent(agentIn(over, 'a1'), now)) || {}).permissionDecision));
const hard = withEnv({ MY_CODEX_AGENT_HARD_BUDGET: '10000000' }, () => parsed(guard.guardAgent(agentIn(over, 'a1'), now)));
check('hard cap denies when set', hard && hard.permissionDecision === 'deny' && /final report/.test(hard.permissionDecisionReason));
check('token and minute env 0 disable the soft budget', withEnv({ MY_CODEX_AGENT_TOKEN_BUDGET: '0', MY_CODEX_AGENT_MAX_MINUTES: '0' }, () => guard.guardAgent(agentIn(rollout(old, [99999999], 'S4'), 'a4'), now)) === '');
check('main session is never denied or nudged', withEnv({ MY_CODEX_AGENT_HARD_BUDGET: '1' }, () => guard.guardAgent({ session_id: 'S2', transcript_path: over }, now)) === '');

// Active time: idle gaps count 0, active work counts
check('idle gaps do not count toward age', guard.guardAgent(agentIn(timedRollout(old, [60, 60, 60], 'S5'), 'i1'), now) === '');
const busy = timedRollout(old, Array(24).fill(4), 'S6');
check('active minutes over the limit are recorded', guard.scan(busy, false).activeMs === 96 * 60000 && /handoff file/.test((parsed(guard.guardAgent(agentIn(busy, 'b1'), now)) || {}).additionalContext || ''));
check('state and notice show active minutes', JSON.parse(fs.readFileSync(path.join(tmp, 'my-codex-agent-budget', 'S6', 'b1.json'), 'utf8')).minutes === 96 && /active 96 min/.test((parsed(guard.noticeLead({ session_id: 'S6' }, 'PostToolUse', now)) || {}).additionalContext || ''));
check('idle threshold env override', withEnv({ MY_CODEX_AGENT_IDLE_GAP_MINUTES: '10' }, () => guard.scan(timedRollout(old, [8, 8], 'S7'), false).activeMs) === 16 * 60000);
const incT = timedRollout(old, [1, 1], 'S8');
guard.scan(incT, true);
const l = JSON.stringify({ ...JSON.parse(tokens(1)), timestamp: '2026-12-01T09:03:00.000Z' });
fs.appendFileSync(incT, l + '\n' + l.slice(0, 20));
fs.appendFileSync(incT, l.slice(20) + '\n');
check('incremental active time equals a full parse', guard.scan(incT, true).activeMs === guard.scan(incT, false).activeMs && guard.scan(incT, false).activeMs === 3 * 60000);

// Fail open
const garbage = path.join(tmp, 'garbage.jsonl');
fs.writeFileSync(garbage, 'not json\n{"half":');
check('malformed rollout fails open', guard.guardAgent(agentIn(garbage, 'g1'), now) === '');
check('missing rollout fails open', guard.guardAgent(agentIn(path.join(tmp, 'nope.jsonl'), 'g2'), now) === '');
const run = (args, stdin) => cp.spawnSync('node', [GUARD, ...args], { input: stdin, encoding: 'utf8', env: { ...process.env, TMPDIR: tmp } });
check('malformed stdin prints nothing and exits 0', ['[]', ['notice']].every((a) => { const r = run(Array.isArray(a) ? a : [], '{{{'); return r.status === 0 && r.stdout === ''; }));

// Lead side (session S2 holds agent a1 over budget, a3 is in S3)
const lead = (sid, at, event) => guard.noticeLead({ session_id: sid }, event || 'UserPromptSubmit', at);
check('notice never fires for an agent payload', guard.noticeLead({ session_id: 'S2', agent_id: 'a1' }, 'PostToolUse', now) === '');
const n1 = parsed(lead('S2', now, 'PostToolUse'));
check('lead gets one [AgentBudget] block with the Boss instruction', n1 && n1.hookEventName === 'PostToolUse' && /\[AgentBudget\]/.test(n1.additionalContext) && /a1/.test(n1.additionalContext) && /Boss decides per agent/.test(n1.additionalContext) && /never killed without the user's OK/.test(n1.additionalContext));
check('notice is not repeated', lead('S2', now + 10 * 60000) === '');
fs.writeFileSync(over, fs.readFileSync(over, 'utf8') + tokens(20000000) + '\n');
guard.guardAgent(agentIn(over, 'a1'), now);
check('notice is throttled even when the agent got worse', lead('S2', now + 60000) === '');
check('notice returns once the agent is 50% worse and the throttle passed', /a1/.test((parsed(lead('S2', now + 10 * 60000)) || {}).additionalContext || ''));
check('other session sees nothing', lead('S-none', now) === '');

// Token cache: incremental sum equals a full parse, partial trailing line included
const inc = rollout(fresh, [100, 200], 'S9');
guard.usage(inc, true);
fs.appendFileSync(inc, tokens(300) + '\n' + tokens(400).slice(0, 30));
const mid = guard.usage(inc, true);
fs.appendFileSync(inc, tokens(400).slice(30) + '\n');
check('incremental sum skips a partial line', mid === 600);
check('incremental cache matches a full parse', guard.usage(inc, true) === guard.usage(inc, false) && guard.usage(inc, false) === 1000);

process.exit(results.every(Boolean) ? 0 : 1);
