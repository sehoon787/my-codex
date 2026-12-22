#!/usr/bin/env node
// Learning review: look back over a finished session and record when an
// approved learned skill was used (hooks/learning-cli.js). Codex port of
// my-claude's hooks/learning-review.js. Deterministic, no LLM call, no
// network, prints nothing, never throws.
//
// Codex suggests nothing itself: rule candidates come from Claude Code's
// project memory and are queued and approved on the my-claude side (rules
// approved there, or here, are shared; see learning-cli.js sync).
//
// When it runs. Codex has no SessionEnd, and its Stop hook fires after every
// turn, so a review at Stop would re-read the rollout every turn. Instead:
//   mark     Stop: record "session S has a rollout to review" (one small file
//            per session in ~/.codex/.learning/, overwritten each turn).
//   pending  SessionStart: review each marked session once, from its complete
//            rollout, then drop the marker. A resumed or still-running session
//            is marked again by its next Stop; recording a use twice is
//            harmless.
//
// A use is a `$learned-*` skill the session mentioned; the curator ages
// skills by last use.
//
//   node learning-review.js mark      (stdin: Stop payload)
//   node learning-review.js pending   (SessionStart; no stdin needed)
'use strict';
const fs = require('fs');
const path = require('path');
const store = require('./learning-store.js');
const adoption = require('./adoption-store.js');
const tracker = require('./adoption-tracker.js');

const TRANSCRIPT_TAIL_BYTES = 32 * 1024 * 1024;
// Markers for sessions nobody resumed within this long are dropped unreviewed.
const MARKER_MAX_AGE_DAYS = 30;
// Bounds the SessionStart cost when many sessions ended since the last one.
const MARKERS_PER_START = 5;

// ---------------------------------------------------------------- rollout

function readTail(file) {
  const fd = fs.openSync(file, 'r');
  try {
    const size = fs.fstatSync(fd).size;
    const len = Math.min(size, TRANSCRIPT_TAIL_BYTES);
    const buf = Buffer.alloc(len);
    fs.readSync(fd, buf, 0, len, size - len);
    const text = buf.toString('utf8');
    // A cut-off first line is not a record.
    return len < size ? text.slice(text.indexOf('\n') + 1) : text;
  } finally {
    fs.closeSync(fd);
  }
}

// Slugs of learned-* skills the session used. Uses come from the adoption
// tracker's parser (skills as "$name"), so both loops read a rollout the same way.
function learnedSkillUses(file, home) {
  let text = '';
  try { text = readTail(file); } catch { return []; }
  const records = [];
  for (const line of text.split('\n')) {
    if (!line || !tracker.RELEVANT.test(line)) continue;
    try { records.push(JSON.parse(line)); } catch { /* skip a malformed line */ }
  }
  const used = new Set();
  for (const turn of tracker.extractTurns(records, tracker.adoptionIgnore(home))) {
    for (const o of turn.offers) {
      const name = String(o.id).replace(/^\$/, '');
      if (o.kind === 'skill' && name.startsWith(store.LEARNED_PREFIX)) used.add(name);
    }
  }
  return [...used];
}

// ---------------------------------------------------------------- record

function markUsed(state, slug, now) {
  const item = state.items[slug];
  if (!item || item.status === 'archived') return false;
  state.items[slug] = Object.assign({}, item, { last_used_at: store.iso(now) });
  return true;
}

// Records the use of every approved learned skill the rollout mentions.
// Returns the slugs recorded.
function review(opts) {
  const o = opts || {};
  const now = o.now || Date.now();
  if (!o.transcriptPath) return [];
  const state = store.readState(o.home);
  const used = learnedSkillUses(o.transcriptPath, o.home).filter((slug) => markUsed(state, slug, now));
  if (used.length) store.writeState(o.home, state);
  return used;
}

// ---------------------------------------------------------------- markers

function markerPath(home, session) {
  return path.join(store.learningPaths(home).scratch, `review-${String(session).replace(/[^A-Za-z0-9_-]/g, '_').slice(0, 128)}.json`);
}

// Stop: remember the root session's rollout for the next SessionStart.
function mark(input, home, now) {
  if (!input || input.agent_id || !input.session_id || !input.transcript_path) return;
  store.writeAtomic(markerPath(home, input.session_id), JSON.stringify({
    session: String(input.session_id), transcript_path: String(input.transcript_path), ts: store.iso(now || Date.now()),
  }) + '\n');
}

// SessionStart: review each marked session (oldest first), then drop it.
function reviewPending(home, now) {
  const at = now || Date.now();
  const dir = store.learningPaths(home).scratch;
  let names = [];
  try { names = fs.readdirSync(dir).filter((n) => /^review-.+\.json$/.test(n)); } catch { return []; }
  const markers = names
    .map((n) => ({ file: path.join(dir, n), m: adoption.readJson(path.join(dir, n), null) }))
    .filter(({ file, m }) => {
      const t = m && Date.parse(m.ts);
      if (m && m.transcript_path && Number.isFinite(t) && at - t < MARKER_MAX_AGE_DAYS * store.DAY_MS) return true;
      try { fs.unlinkSync(file); } catch { /* already gone */ }
      return false;
    })
    .sort((a, b) => Date.parse(a.m.ts) - Date.parse(b.m.ts))
    .slice(0, MARKERS_PER_START);
  const used = [];
  for (const { file, m } of markers) {
    if (store.exists(m.transcript_path)) used.push(...review({ home, now: at, transcriptPath: m.transcript_path, session: m.session }));
    try { fs.unlinkSync(file); } catch { /* already gone */ }
  }
  return used;
}

function main(mode) {
  if (mode === 'pending') { reviewPending(); return; }
  let input = {};
  try { input = JSON.parse(fs.readFileSync(0, 'utf8') || '{}'); } catch { return; }
  if (mode === 'mark') mark(input);
}

module.exports = { learnedSkillUses, mark, markerPath, review, reviewPending };

if (require.main === module) {
  try { main(process.argv[2]); } catch { /* fail open: a hook must never error */ }
}
