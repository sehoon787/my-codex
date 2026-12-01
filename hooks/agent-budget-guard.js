#!/usr/bin/env node
// Background-agent budget guard. Nothing is killed by default: an agent in the
// middle of an experiment or merge must not be cut off, so the lead decides.
//
//   node agent-budget-guard.js          PreToolUse. Inside a sub-agent (payload has
//     agent_id; transcript_path is the agent's own rollout) it sums input-side
//     tokens (every model call's last_token_usage.input_tokens). Past the soft
//     budget it records the agent in a per-session state dir under os.tmpdir()
//     and nudges the agent ONCE to write a handoff file. Only a hard cap, if
//     set, denies tool calls.
//   node agent-budget-guard.js notice <Event>   UserPromptSubmit / PostToolUse. In the
//     main session only, prints one [AgentBudget] block for newly over-budget
//     agents (or ones >=50% worse since the last notice), throttled.
//
// Env: MY_CODEX_AGENT_TOKEN_BUDGET (default 15,000,000; 0 disables),
//      MY_CODEX_AGENT_MAX_MINUTES (ACTIVE minutes, default 90; 0 disables). Active time is the
//        sum of gaps between consecutive rollout timestamps; a gap longer than the idle
//        threshold (an agent waiting for a message) counts as 0.
//      MY_CODEX_AGENT_IDLE_GAP_MINUTES (idle threshold, default 5),
//      MY_CODEX_AGENT_HARD_BUDGET (input tokens; default 0 = no hard deny).
// The main session is never denied; any error fails open.
'use strict';
const fs = require('fs'), os = require('os'), path = require('path'), crypto = require('crypto');

const DEFAULT_TOKEN_BUDGET = 15000000;
const DEFAULT_MAX_MINUTES = 90;
const DEFAULT_IDLE_GAP_MINUTES = 5;
const MS_PER_MINUTE = 60000;
const FIRST_LINE_BYTES = 4096;
const RECENT_CALLS = 5;
const RECENT_TEXT_CHARS = 80;
const WORSE_FACTOR = 1.5;
const NOTICE_THROTTLE_MS = 5 * MS_PER_MINUTE;
const STATE_ROOT = () => path.join(os.tmpdir(), 'my-codex-agent-budget');

function limit(name, fallback) {
  const raw = process.env[name];
  if (raw === undefined || raw === '') return fallback;
  const n = Number(raw);
  return Number.isFinite(n) && n >= 0 ? n : fallback;
}

const safeName = (s) => String(s).replace(/[^A-Za-z0-9._-]/g, '_').slice(0, 80);
const hash = (s) => crypto.createHash('sha1').update(s).digest('hex').slice(0, 16);

function inputTokens(line) {
  try {
    const e = JSON.parse(line);
    const u = e && e.type === 'event_msg' && e.payload && e.payload.type === 'token_count' &&
      e.payload.info && e.payload.info.last_token_usage;
    return u && Number.isFinite(u.input_tokens) ? u.input_tokens : 0;
  } catch (_) { return 0; }
}

function entryTimestamp(line) {
  try {
    const t = Date.parse(JSON.parse(line).timestamp);
    return Number.isFinite(t) ? t : null;
  } catch (_) { return null; }
}

// Sum input tokens and active time in whole lines past the cached offset; the
// cache only advances to the last newline so a half-written line is read again
// next time. Active time adds each gap between consecutive timestamps unless it
// exceeds the idle threshold.
function scan(transcriptPath, useCache) {
  const file = path.join(os.tmpdir(), `my-codex-agent-tokens-${hash(transcriptPath)}.json`);
  const size = fs.statSync(transcriptPath).size;
  const idleGapMs = limit('MY_CODEX_AGENT_IDLE_GAP_MINUTES', DEFAULT_IDLE_GAP_MINUTES) * MS_PER_MINUTE;
  let state = { offset: 0, sum: 0, lastTs: null, activeMs: 0 };
  if (useCache) {
    try {
      const c = JSON.parse(fs.readFileSync(file, 'utf8'));
      if (c.offset <= size && Number.isFinite(c.active_ms)) state = { offset: c.offset, sum: c.sum, lastTs: c.last_ts, activeMs: c.active_ms };
    } catch (_) { /* no cache yet */ }
  }
  const buf = Buffer.alloc(size - state.offset);
  const fd = fs.openSync(transcriptPath, 'r');
  try { fs.readSync(fd, buf, 0, buf.length, state.offset); } finally { fs.closeSync(fd); }
  const end = buf.lastIndexOf(10) + 1;
  let sum = state.sum, lastTs = state.lastTs, activeMs = state.activeMs;
  for (const line of buf.subarray(0, end).toString('utf8').split('\n')) {
    if (!line) continue;
    sum += inputTokens(line);
    const ts = entryTimestamp(line);
    if (ts === null) continue;
    const gap = lastTs === null ? 0 : ts - lastTs;
    if (gap > 0 && gap <= idleGapMs) activeMs += gap;
    lastTs = ts;
  }
  if (useCache) {
    try { fs.writeFileSync(file, JSON.stringify({ offset: state.offset + end, sum, last_ts: lastTs, active_ms: activeMs })); } catch (_) { /* cache is optional */ }
  }
  return { sum, activeMs };
}

const usage = (transcriptPath, useCache) => scan(transcriptPath, useCache).sum;

// First rollout line: the root session id (a sub-agent rollout carries its
// parent's session_id), which keys the per-session state dir.
function rolloutMeta(transcriptPath) {
  const buf = Buffer.alloc(FIRST_LINE_BYTES);
  const fd = fs.openSync(transcriptPath, 'r');
  let n;
  try { n = fs.readSync(fd, buf, 0, buf.length, 0); } finally { fs.closeSync(fd); }
  const first = JSON.parse(buf.subarray(0, n).toString('utf8').split('\n')[0]);
  return { sessionId: first.payload && first.payload.session_id };
}

const sessionDir = (sessionId) => path.join(STATE_ROOT(), safeName(sessionId));
const handoffPath = (agentId) => path.join(os.tmpdir(), 'agent-handoff', `${safeName(agentId)}.md`);

function recentCall(input) {
  const ti = input.tool_input || {};
  const text = String(ti.cmd || ti.command || ti.path || ti.file_path || '').replace(/\s+/g, ' ').slice(0, RECENT_TEXT_CHARS);
  return `${input.tool_name || 'tool'}${text ? ' ' + text : ''}`;
}

function nudge(handoff) {
  return `Agent budget: your context is over budget, so every further call re-reads a huge history. Reach a safe point, then write a compact handoff file (at most 40 lines) to ${handoff}: goal, done, decisions, current state, next steps and resume commands, key paths, and any remote jobs that must NOT be killed. Finish your current step and return your final report naming that file. Do not start new long waits and do not stop or kill remote jobs.`;
}

const hookJson = (event, fields) => JSON.stringify({ hookSpecificOutput: { hookEventName: event, ...fields } });

// PreToolUse inside a sub-agent. Returns the hook stdout string, or ''.
function guardAgent(input, now) {
  if (!input || !input.agent_id || !input.transcript_path) return '';
  try {
    const maxTokens = limit('MY_CODEX_AGENT_TOKEN_BUDGET', DEFAULT_TOKEN_BUDGET);
    const maxMinutes = limit('MY_CODEX_AGENT_MAX_MINUTES', DEFAULT_MAX_MINUTES);
    const hardCap = limit('MY_CODEX_AGENT_HARD_BUDGET', 0);
    if (maxTokens === 0 && maxMinutes === 0 && hardCap === 0) return '';
    const meta = rolloutMeta(input.transcript_path);
    const { sum: tokens, activeMs } = scan(input.transcript_path, true);
    const minutes = activeMs / MS_PER_MINUTE;
    if (hardCap > 0 && tokens > hardCap) {
      return hookJson('PreToolUse', { permissionDecision: 'deny', permissionDecisionReason: `Agent hard budget: ${tokens} input tokens (cap ${hardCap}). Write down state and resume steps, then return your final report.` });
    }
    const over = (maxTokens > 0 && tokens > maxTokens) || (maxMinutes > 0 && minutes > maxMinutes);
    if (!over) return '';
    const dir = sessionDir(meta.sessionId || input.session_id || 'unknown');
    const file = path.join(dir, `${safeName(input.agent_id)}.json`);
    let rec = { agent_id: input.agent_id, agent_type: input.agent_type || '', calls: 0, recent: [], nudged: false, noticed_tokens: 0, noticed: false };
    try { rec = { ...rec, ...JSON.parse(fs.readFileSync(file, 'utf8')) }; } catch (_) { /* first record */ }
    const first = !rec.nudged;
    const next = { ...rec, tokens, minutes: Math.round(minutes), calls: rec.calls + 1, recent: [...rec.recent, recentCall(input)].slice(-RECENT_CALLS), nudged: true, handoff: handoffPath(input.agent_id) };
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(file, JSON.stringify(next));
    return first ? hookJson('PreToolUse', { additionalContext: nudge(next.handoff) }) : '';
  } catch (_) { return ''; }
}

const mb = (n) => `${(n / 1e6).toFixed(1)}M`;

// Main-session notice. Returns the hook stdout string, or ''.
function noticeLead(input, event, now) {
  if (!input || input.agent_id || !input.session_id) return '';
  try {
    const dir = sessionDir(input.session_id);
    const stamp = path.join(dir, '.notice');
    let last = 0;
    try { last = Number(fs.readFileSync(stamp, 'utf8')) || 0; } catch (_) { /* never noticed */ }
    if (now - last < NOTICE_THROTTLE_MS) return '';
    const fresh = [];
    for (const f of fs.readdirSync(dir)) {
      if (!f.endsWith('.json')) continue;
      const rec = JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8'));
      if (!rec.noticed || rec.tokens >= rec.noticed_tokens * WORSE_FACTOR) fresh.push([f, rec]);
    }
    if (!fresh.length) return '';
    const lines = fresh.map(([, r]) => `- ${r.agent_type || 'agent'} ${r.agent_id}: ${mb(r.tokens)} input tokens, active ${r.minutes} min, ${r.calls} calls since over budget; recent: ${r.recent.join(' | ')}; handoff: ${r.handoff}`);
    for (const [f, r] of fresh) fs.writeFileSync(path.join(dir, f), JSON.stringify({ ...r, noticed: true, noticed_tokens: r.tokens }));
    fs.writeFileSync(stamp, String(now));
    const text = `[AgentBudget] agents over the soft budget (each was nudged to write a handoff file):\n${lines.join('\n')}\nBoss decides per agent: graceful stop (message it to reach a safe point, record state, report) / let it finish / stop now if idle or looping on polls. Continue by spawning a fresh agent with the handoff file as its prompt (cheaper model unless needed), not by resuming the old one. Remote jobs (experiments, queues, containers) are never killed without the user's OK.`;
    return hookJson(event, { additionalContext: text });
  } catch (_) { return ''; }
}

function main() {
  let input = null;
  try { input = JSON.parse(fs.readFileSync(0, 'utf8')); } catch (_) { return; }
  const out = process.argv[2] === 'notice'
    ? noticeLead(input, process.argv[3] || 'UserPromptSubmit', Date.now())
    : guardAgent(input, Date.now());
  if (out) process.stdout.write(out);
}

if (require.main === module) main();
module.exports = { guardAgent, noticeLead, usage, scan };
