#!/usr/bin/env node
// Learning loop (hooks/learning-store.js, learning-review.js, learning-cli.js),
// Codex port of my-claude's tests/learning-loop.test.js: the Stop marker ->
// SessionStart review (learned-skill use), approval into the user-owned layer
// (learned-rules + the AGENTS.md learned section, skills/learned-*), the
// curator (rules never age, skills do), rollback, SessionStart surfacing, and
// the rules shared with my-claude (mirror, repair, archive, hand edits). Runs against synthetic $HOMEs
// only — never the developer's real ~/.codex or ~/.config/agent-harness.
// `node tests/learning-loop.test.js`
'use strict';
const fs = require('fs'), os = require('os'), path = require('path'), cp = require('child_process');

const REPO_ROOT = path.resolve(__dirname, '..');
const HOOKS = path.join(REPO_ROOT, 'hooks');
const REVIEW = path.join(HOOKS, 'learning-review.js');
const BIN = path.join(REPO_ROOT, 'bin', 'my-codex-learn');
const store = require(path.join(HOOKS, 'learning-store.js'));
const review = require(REVIEW);
const cli = require(path.join(HOOKS, 'learning-cli.js'));
const reg = require(path.join(HOOKS, 'build-registry.js'));

const results = [];
function check(name, ok, detail) {
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}${detail && !ok ? '  (' + detail + ')' : ''}`);
  results.push(!!ok);
}

const ROOT = fs.mkdtempSync(path.join(os.tmpdir(), 'learning-'));
const DAY = 24 * 60 * 60 * 1000;
const NOW = Date.now();
let homeSeq = 0;
function newHome() {
  const h = path.join(ROOT, `home${++homeSeq}`);
  fs.mkdirSync(h, { recursive: true });
  return h;
}

function runCli(home, argv, now) {
  let out = '';
  const code = cli.main(argv, { home, now: now || NOW, out: (s) => { out += s; } });
  return { code, out };
}


// Pending Codex rows (what older versions queued; nothing queues them now).
function seedRows(home, cands, now, session) {
  const rows = store.readSuggestions(home);
  const added = [];
  for (const c of cands) {
    const n = rows.reduce((max, r) => Math.max(max, parseInt(String(r.id).slice(1), 10) || 0), 0);
    const row = Object.assign({ id: `L${n + 1}`, status: 'pending', key: `seed:${n + 1}`, created_at: new Date(now || NOW).toISOString(), harness: 'codex', session: session || 's' }, c);
    rows.push(row);
    added.push(row);
  }
  store.writeSuggestions(home, rows);
  return added;
}
const ruleRow = (text) => ({ kind: 'rule', text, context: null, scope: 'global', evidence: [] });
const skillRow = (name) => ({ kind: 'skill', name, steps: [{ id: '$investigate', kind: 'skill' }, { id: 'debugger', kind: 'agent' }], intents: ['Debug'], evidence: ['w0', 'w1', 'w2'] });
// An item my-claude approved and shared (invented text), as it writes it.
function claudeItem(slug, over) {
  return Object.assign({ slug, kind: 'rule', status: 'active', pinned: false, path: `/h/.claude/rules/user/${slug}.md`, suggestion: 'L9', approved_at: new Date(NOW).toISOString(), last_used_at: null, harness: 'claude', targets: ['claude', 'codex'], text: 'Name every temp file after its test.', source_text: 'tmp files should be named like the test' }, over || {});
}
function putState(home, items) {
  store.writeState(home, { items: Object.fromEntries(items.map((it) => [it.slug, it])), last_curate_at: null });
}

// ---------------------------------------------------------------- rollouts
// Shapes observed in codex-cli 0.158 rollouts (see tests/adoption-ledger.test.js).

const started = (turn) => JSON.stringify({ type: 'event_msg', payload: { type: 'task_started', turn_id: turn } });
function userLine(text) {
  return JSON.stringify({ type: 'event_msg', payload: { type: 'item_completed', item: { type: 'UserMessage', content: [{ type: 'text', text }] } } });
}
function agentLine(text) {
  return JSON.stringify({ type: 'event_msg', payload: { type: 'item_completed', item: { type: 'AgentMessage', content: [{ type: 'Text', text: text || 'done' }] } } });
}
function spawnLine(agentType) {
  return JSON.stringify({ type: 'response_item', payload: { type: 'function_call', name: 'spawn_agent', arguments: JSON.stringify({ agent_type: agentType, message: 'x' }), call_id: `c${Math.random()}` } });
}
function skillLine(name) {
  return JSON.stringify({ type: 'response_item', payload: { type: 'message', role: 'user', content: [{ type: 'input_text', text: `<skill>\n<name>${name}</name>\n<path>/h/.codex/skills/${name}/SKILL.md</path>\nbody</skill>` }] } });
}
function toolOutputLine(text) {
  return JSON.stringify({ type: 'response_item', payload: { type: 'function_call_output', call_id: 'c0', output: text } });
}
function hookPromptLine(text) {
  return JSON.stringify({ type: 'event_msg', payload: { type: 'item_completed', item: { type: 'HookPrompt', text } } });
}
function writeRollout(lines) {
  const file = path.join(ROOT, `rollout-${Math.random().toString(36).slice(2)}.jsonl`);
  fs.writeFileSync(file, lines.join('\n') + '\n');
  return file;
}

// ---------------------------------------------------------------- rollout scan

{
  const HOME = newHome();
  const file = writeRollout([
    started('t1'),
    userLine('Always use the executor for this. Build the report.'),
    spawnLine('executor'),
    agentLine(),
    started('t2'),
    userLine('표는 항상 한국어로 작성해줘, 영어 헤더 쓰지 마'),
    skillLine('learned-investigate-then-debugger'),
    agentLine(),
    started('t3'),
    userLine("Don't use emojis. Never add a summary table."),
    agentLine(),
  ]);
  check('$learned-* skill use is recorded (without the $)', review.learnedSkillUses(file, HOME).join() === 'learned-investigate-then-debugger', review.learnedSkillUses(file, HOME).join());
  check('regex rule detection is gone', ['isCorrection', 'correctionText', 'pickRules', 'scanTimeline', 'queueSuggestions', 'workflowCandidates'].every((n) => !(n in review)));
  // Reviewing corrections and an accepted chain queues nothing.
  const ledger = [];
  for (let i = 0; i < 3; i++) ledger.push({ ts: new Date(NOW - DAY).toISOString(), harness: 'codex', session: `w${i}`, kind: 'skill', id: '$investigate', intent: 'Debug', verdict: 'accept', signal: 'reply', evidence: 'x' }, { ts: new Date(NOW - DAY + 60000).toISOString(), harness: 'codex', session: `w${i}`, kind: 'agent', id: 'debugger', intent: 'Debug', verdict: 'accept', signal: 'reply', evidence: 'x' });
  store.writeAtomic(path.join(HOME, '.config', 'agent-harness', 'adoption-ledger.jsonl'), ledger.map((e) => JSON.stringify(e) + '\n').join(''));
  review.review({ home: HOME, now: NOW, transcriptPath: file, session: 's' });
  check('corrections and accepted chains create no suggestions', store.readSuggestions(HOME).length === 0 && !store.readAudit(HOME).some((r) => r.action === 'suggest'));
}

// ---------------------------------------------------------------- Stop mark -> SessionStart review (spawned)

{
  const HOME = newHome();
  const rollout = writeRollout([
    started('t1'), userLine('Summarize the release notes'), spawnLine('executor'), agentLine(),
    started('t2'), userLine('Use the saved flow'), skillLine('learned-demo-flow'), agentLine(),
    started('t3'), userLine('표는 항상 한국어로 작성해줘, 영어 헤더 쓰지 마'), agentLine(),
  ]);
  const skillFile = path.join(HOME, '.codex', 'skills', 'learned-demo-flow');
  store.writeAtomic(path.join(skillFile, 'SKILL.md'), '---\nname: learned-demo-flow\n---\n');
  putState(HOME, [{ slug: 'learned-demo-flow', kind: 'skill', status: 'active', pinned: false, path: skillFile, suggestion: 'L1', approved_at: new Date(NOW - 5 * DAY).toISOString(), last_used_at: null, harness: 'codex' }]);
  const env = Object.assign({}, process.env, { HOME, USERPROFILE: HOME });
  const stop = { hook_event_name: 'Stop', session_id: 'sess-a', turn_id: 't2', transcript_path: rollout, stop_hook_active: false, last_assistant_message: 'ok' };
  const m = cp.spawnSync('node', [REVIEW, 'mark'], { env, encoding: 'utf8', input: JSON.stringify(stop) });
  check('mark: exits 0 and prints nothing', m.status === 0 && m.stdout === '' && m.stderr === '', m.stderr);
  check('mark: one marker for the session, nothing reviewed yet', fs.existsSync(review.markerPath(HOME, 'sess-a')) && !store.readState(HOME).items['learned-demo-flow'].last_used_at);
  const sub = cp.spawnSync('node', [REVIEW, 'mark'], { env, encoding: 'utf8', input: JSON.stringify(Object.assign({}, stop, { session_id: 'sub-1', agent_id: 'a1' })) });
  check('mark: a subagent Stop writes no marker', sub.status === 0 && !fs.existsSync(review.markerPath(HOME, 'sub-1')));
  const t0 = Date.now();
  const r = cp.spawnSync('node', [REVIEW, 'pending'], { env, encoding: 'utf8' });
  const ms = Date.now() - t0;
  check('pending: exits 0 and prints nothing', r.status === 0 && r.stdout === '' && r.stderr === '', `stdout=${JSON.stringify(r.stdout)} stderr=${r.stderr}`);
  check('pending: runs under 500 ms (process start included)', ms < 500, `${ms} ms`);
  check('pending: the use of the learned skill is recorded', !!store.readState(HOME).items['learned-demo-flow'].last_used_at);
  check('pending: the Korean correction queued nothing', store.readSuggestions(HOME).length === 0);
  check('pending: the marker is consumed (each session reviewed once)', !fs.existsSync(review.markerPath(HOME, 'sess-a')));
  check('nothing written to learned-rules/ or AGENTS.md by a review',
    !fs.existsSync(path.join(HOME, '.codex', 'learned-rules')) && !fs.existsSync(path.join(HOME, '.codex', 'AGENTS.md')));

  const bad = cp.spawnSync('node', [REVIEW, 'mark'], { env, encoding: 'utf8', input: 'not json' });
  check('malformed payload -> silent exit 0', bad.status === 0 && bad.stdout === '');
  cp.spawnSync('node', [REVIEW, 'mark'], { env, encoding: 'utf8', input: JSON.stringify({ session_id: 'gone', transcript_path: path.join(ROOT, 'nope.jsonl') }) });
  const missing = cp.spawnSync('node', [REVIEW, 'pending'], { env, encoding: 'utf8' });
  check('missing rollout -> silent exit 0, marker dropped', missing.status === 0 && missing.stdout === '' && !fs.existsSync(review.markerPath(HOME, 'gone')));
  const scratch = store.learningPaths(HOME).scratch;
  store.writeAtomic(path.join(scratch, 'review-old.json'), JSON.stringify({ session: 'old', transcript_path: rollout, ts: new Date(NOW - 40 * DAY).toISOString() }));
  review.reviewPending(HOME, NOW);
  check('markers older than 30 days are dropped unreviewed', !fs.existsSync(path.join(scratch, 'review-old.json')));
}

// ---------------------------------------------------------------- shared store (my-claude rows)

{
  // Shared with my-claude: its rows (explicit "claude" or legacy without a
  // harness) are neither shown nor counted nor touched, and ids stay unique.
  const HOME = newHome();
  const p = store.learningPaths(HOME);
  const claudeRows = [
    { id: 'L1', kind: 'rule', status: 'pending', key: 'rule:always claude', text: 'Always claude', created_at: new Date(NOW).toISOString(), harness: 'claude', session: 'c' },
    { id: 'L2', kind: 'rule', status: 'pending', key: 'rule:always legacy', text: 'Always legacy', created_at: new Date(NOW).toISOString(), session: 'c' },
  ];
  store.writeAtomic(p.suggestions, claudeRows.map((r) => JSON.stringify(r) + '\n').join(''));
  runCli(HOME, ['sync']);
  runCli(HOME, ['session-start']);
  seedRows(HOME, [ruleRow('Always claude')]);
  const rows = store.readSuggestions(HOME);
  check('shared store: my-claude rows kept byte for byte', fs.readFileSync(p.suggestions, 'utf8').startsWith(claudeRows.map((r) => JSON.stringify(r) + '\n').join('')));
  check('shared store: same text from Codex is its own suggestion with the next id', rows.length === 3 && rows[2].id === 'L3' && rows[2].harness === 'codex', JSON.stringify(rows.map((r) => r.id)));
  const list = runCli(HOME, ['list']).out;
  check('learn list shows only Codex rows', list.includes('L3') && !list.includes('L1 ') && !list.includes('L2 '), list);
  check('approving another harness\'s suggestion is refused', runCli(HOME, ['approve', 'L1']).code === 1);
  const pend = runCli(HOME, ['dismiss', 'L3']);
  check('an existing pending Codex row can still be dismissed', pend.code === 0 && store.readSuggestions(HOME)[2].status === 'dismissed', pend.out);
}

// ---------------------------------------------------------------- approve rule + skill, AGENTS.md, registry

{
  const HOME = newHome();
  const PROJECT = path.join(ROOT, 'project');
  fs.mkdirSync(PROJECT, { recursive: true });
  const agentsMd = path.join(HOME, '.codex', 'AGENTS.md');
  const userAgents = '# my-codex\n\n## Default Agent\n<!-- my-codex:default-agent -->\n\nBoss.\n\n## My own notes\n\nKeep me.\n';
  store.writeAtomic(agentsMd, userAgents);
  fs.chmodSync(agentsMd, 0o640);
  seedRows(HOME, [{ kind: 'rule', text: '표는 항상 한국어로 작성해줘, 영어 헤더 쓰지 마', context: { kind: 'agent', id: 'executor' }, scope: 'global', evidence: ['sess-a'] }], NOW, 'sess-a');
  const a = runCli(HOME, ['approve', 'L1', '--as', 'Write tables in Korean, with no English headers.']);
  const ruleFile = path.join(HOME, '.codex', 'learned-rules', 'learned-write-tables-in-korean-with-no-english.md');
  const ruleText = fs.existsSync(ruleFile) ? fs.readFileSync(ruleFile, 'utf8') : '';
  check('approve rule -> ~/.codex/learned-rules/learned-<slug>.md', a.code === 0 && ruleText !== '', a.out);
  const fm = reg.parseSkillFrontmatter(ruleText) || {};
  check('rule frontmatter: date, source, suggestion, evidence', /source: learning-loop/.test(ruleText) && /suggestion: L1/.test(ruleText) && /evidence: \["sess-a"\]/.test(ruleText) && /^date: \d{4}-\d{2}-\d{2}$/m.test(ruleText), JSON.stringify(fm));
  check('rule body: imperative English + original sentence quoted', ruleText.includes('- Write tables in Korean, with no English headers.') && ruleText.includes('> 표는 항상 한국어로 작성해줘, 영어 헤더 쓰지 마') && ruleText.includes('`executor`'));
  const md = fs.readFileSync(agentsMd, 'utf8');
  check('AGENTS.md: learned section appended with the marker', md.includes(`${store.AGENTS_HEADING}\n${store.AGENTS_MARKER}\n`) && md.includes('- Write tables in Korean, with no English headers. (`learned-write-tables-in-korean-with-no-english`)'), md);
  check('AGENTS.md: everything outside the section kept byte for byte', md.startsWith(userAgents.replace(/\n+$/, '')) && store.stripAgentsSection(md).replace(/\n+$/, '') === userAgents.replace(/\n+$/, ''));
  check('AGENTS.md: file mode kept', (fs.statSync(agentsMd).mode & 0o777) === 0o640, (fs.statSync(agentsMd).mode & 0o777).toString(8));
  check('approved suggestion marked approved', store.readSuggestions(HOME)[0].status === 'approved');
  const approveAudit = store.readAudit(HOME).find((r) => r.action === 'approve');
  check('approve audited with before/after paths', approveAudit && approveAudit.before.path === null && approveAudit.after.path === ruleFile && approveAudit.harness === 'codex');
  check('approving twice is refused', runCli(HOME, ['approve', 'L1']).code === 1);

  seedRows(HOME, [{ kind: 'rule', text: '항상 존댓말로 답해줘', context: null, scope: 'global', evidence: ['s'] }], NOW, 's');
  runCli(HOME, ['approve', 'L2']);
  check('Korean-only rule without --as gets a stable slug', fs.existsSync(path.join(HOME, '.codex', 'learned-rules', 'learned-rule-l2.md')));
  check('AGENTS.md: a rule without --as is stated with the quoted sentence', fs.readFileSync(agentsMd, 'utf8').includes('Follow the user\'s instruction: "항상 존댓말로 답해줘" (`learned-rule-l2`)'));
  check('sync-agents is idempotent (no rewrite when nothing changed)', store.syncAgentsSection(HOME) === false);

  seedRows(HOME, [skillRow('learned-investigate-then-debugger')]);
  const b = runCli(HOME, ['approve', 'L3']);
  const skillFile = path.join(HOME, '.codex', 'skills', 'learned-investigate-then-debugger', 'SKILL.md');
  const skillText = fs.existsSync(skillFile) ? fs.readFileSync(skillFile, 'utf8') : '';
  const sfm = reg.parseSkillFrontmatter(skillText) || {};
  check('approve skill -> ~/.codex/skills/learned-<slug>/SKILL.md', b.code === 0 && sfm.name === 'learned-investigate-then-debugger', b.out);
  check('skill description names the intent and its keywords', /Debug/.test(sfm.description) && /Use for .*debug/.test(sfm.description), sfm.description);
  check('skill body is an ordered Codex procedure', skillText.includes('1. Use the `$investigate` skill (mention `$investigate`)') && skillText.includes('2. Use the `debugger` agent (spawn_agent, agent_type `debugger`)') && skillText.includes('## Provenance'), skillText);
  // With the skill manager present, unmanaged skills are normally inactive;
  // learned-* stay active because Codex loads them.
  const managerDir = path.join(HOME, '.codex', 'my-codex');
  store.writeAtomic(path.join(managerDir, 'skill-catalog-state.json'), JSON.stringify({ profile: 'core' }));
  const registry = reg.buildRegistry({ home: HOME, cwd: PROJECT });
  const inReg = (registry.skills || []).find((s) => s.name === 'learned-investigate-then-debugger');
  check('registry picks the learned skill up, active, with its description', inReg && inReg.active === true && /^Learned Debug workflow/.test(inReg.description), JSON.stringify(inReg));
  const debug = ((registry.intents || {}).Debug || []).map((c) => c.name);
  check('registry ranks the learned skill under its intent', debug.includes('learned-investigate-then-debugger'), debug.join(','));

  const list = runCli(HOME, ['list']);
  check('learn list shows learned items', list.out.includes('learned-investigate-then-debugger') && list.out.includes('3/20 live'), list.out);
  check('learn show <id> prints the suggestion', JSON.parse(runCli(HOME, ['show', 'L3']).out).kind === 'skill');
}

// ---------------------------------------------------------------- cap 20

{
  const HOME = newHome();
  const state = { items: {}, last_curate_at: null };
  for (let i = 0; i < 20; i++) {
    const p = path.join(HOME, '.codex', 'learned-rules', `learned-r${i}.md`);
    store.writeAtomic(p, '# r\n\n- Rule r\n');
    state.items[`learned-r${i}`] = { slug: `learned-r${i}`, kind: 'rule', status: i % 2 ? 'stale' : 'active', path: p, approved_at: new Date(NOW).toISOString(), harness: 'codex' };
  }
  store.writeState(HOME, state);
  seedRows(HOME, [{ kind: 'rule', text: 'Always one more', context: null, scope: 'global', evidence: [] }], NOW, 's');
  const r = runCli(HOME, ['approve', 'L1']);
  check('approve beyond 20 live items is refused', r.code === 1 && /curate/.test(r.out) && store.readSuggestions(HOME)[0].status === 'pending', r.out);
  check('cap-20 refusal audited', store.readAudit(HOME).some((a) => a.action === 'cap_refused' && a.suggestion === 'L1'));
  check('no file written on refusal', fs.readdirSync(path.join(HOME, '.codex', 'learned-rules')).length === 20);
}

// ---------------------------------------------------------------- curate + pin + rollback

{
  const HOME = newHome();
  const agentsMd = path.join(HOME, '.codex', 'AGENTS.md');
  seedRows(HOME, [ruleRow('Always alpha'), ruleRow('Always beta'), ruleRow('Always gamma'), skillRow('learned-sa'), skillRow('learned-sb'), skillRow('learned-sc')]);
  for (const id of ['L1', 'L2', 'L3', 'L4', 'L5', 'L6']) runCli(HOME, ['approve', id]);
  const slugs = Object.keys(store.readState(HOME).items).sort();
  check('three rules and three skills approved', slugs.join(',') === 'learned-always-alpha,learned-always-beta,learned-always-gamma,learned-sa,learned-sb,learned-sc', slugs.join(','));
  check('pin <slug> (a skill)', runCli(HOME, ['pin', 'learned-sb']).code === 0 && store.readState(HOME).items['learned-sb'].pinned === true);
  const withUse = store.readState(HOME);
  store.writeState(HOME, Object.assign({}, withUse, { items: Object.assign({}, withUse.items, { 'learned-sc': Object.assign({}, withUse.items['learned-sc'], { last_used_at: new Date(NOW + 20 * DAY).toISOString() }) }) }));

  const dry = runCli(HOME, ['curate', '--dry-run'], NOW + 31 * DAY);
  check('curate --dry-run reports but changes nothing', /Would change/.test(dry.out) && /learned-sa: active -> stale/.test(dry.out) && store.readState(HOME).items['learned-sa'].status === 'active', dry.out);
  runCli(HOME, ['curate'], NOW + 31 * DAY);
  let st = store.readState(HOME).items;
  check('curate: skill unused 31 days -> stale', st['learned-sa'].status === 'stale');
  check('curate: skill used recently -> stays active', st['learned-sc'].status === 'active');
  check('curate: pinned skill -> exempt', st['learned-sb'].status === 'active');
  check('curate: rules do not age (31 days)', ['alpha', 'beta', 'gamma'].every((n) => st[`learned-always-${n}`].status === 'active'));

  const saPath = st['learned-sa'].path;
  runCli(HOME, ['curate'], NOW + 100 * DAY);
  st = store.readState(HOME).items;
  check('curate: skill unused 100 days -> archived (moved, not deleted)', st['learned-sa'].status === 'archived' && !fs.existsSync(saPath)
    && fs.existsSync(st['learned-sa'].archived_path) && st['learned-sa'].archived_path.startsWith(store.learningPaths(HOME).archive));
  check('curate: rules are never archived (100 days) and stay in AGENTS.md', ['alpha', 'beta', 'gamma'].every((n) => st[`learned-always-${n}`].status === 'active' && fs.existsSync(st[`learned-always-${n}`].path))
    && fs.readFileSync(agentsMd, 'utf8').includes('learned-always-alpha'));
  check('curate: pinned skill still exempt at 100 days', st['learned-sb'].status === 'active' && fs.existsSync(st['learned-sb'].path));

  const archiveRow = store.readAudit(HOME).filter((r) => r.action === 'archive' && r.slug === 'learned-sa').pop();
  const rb = runCli(HOME, ['rollback', archiveRow.id], NOW + 100 * DAY);
  st = store.readState(HOME).items;
  check('rollback archive -> skill back in place, status restored', rb.code === 0 && fs.existsSync(saPath) && st['learned-sa'].status === 'stale', rb.out);
  check('rolling back the same mutation twice is refused', runCli(HOME, ['rollback', archiveRow.id]).code === 1);
  check('unknown audit id is refused', runCli(HOME, ['rollback', 'nope']).code === 1);

  const approveRow = store.readAudit(HOME).find((r) => r.action === 'approve' && r.suggestion === 'L4');
  const blocked = runCli(HOME, ['rollback', approveRow.id]);
  const staleRow = store.readAudit(HOME).find((r) => r.action === 'stale' && r.slug === 'learned-sa');
  check('rollback is last-in-first-out per item: a later mutation must go first', blocked.code === 1 && blocked.out.includes(`roll back ${staleRow.id}`) && fs.existsSync(approveRow.after.path), blocked.out);
  check('rollback stale -> active', runCli(HOME, ['rollback', staleRow.id]).code === 0 && store.readState(HOME).items['learned-sa'].status === 'active');
  const rb2 = runCli(HOME, ['rollback', approveRow.id]);
  check('rollback approve (skill) -> dir archived, suggestion pending again', rb2.code === 0 && !fs.existsSync(approveRow.after.path)
    && !store.readState(HOME).items['learned-sa'] && store.readSuggestions(HOME).find((x) => x.id === 'L4').status === 'pending', rb2.out);
  const archived = fs.readdirSync(store.learningPaths(HOME).archive, { recursive: true }).filter((f) => String(f).endsWith('learned-sa'));
  check('rolled-back approval kept in learned-archive/', archived.length >= 1);

  // A stale rule (aged by an older version) returns to active and stays in AGENTS.md.
  const cur = store.readState(HOME);
  store.writeState(HOME, Object.assign({}, cur, { items: Object.assign({}, cur.items, { 'learned-always-alpha': Object.assign({}, cur.items['learned-always-alpha'], { status: 'stale' }) }) }));
  check('a stale rule is still rendered in AGENTS.md', (runCli(HOME, ['sync']), fs.readFileSync(agentsMd, 'utf8').includes('learned-always-alpha')));
  runCli(HOME, ['curate'], NOW + 200 * DAY);
  check('curate: a stale rule goes back to active (audited as reactivate)', store.readState(HOME).items['learned-always-alpha'].status === 'active'
    && store.readAudit(HOME).some((r) => r.action === 'reactivate' && r.slug === 'learned-always-alpha'));

  const alphaApprove = store.readAudit(HOME).find((r) => r.action === 'approve' && r.suggestion === 'L1');
  const alphaLater = store.readAudit(HOME).filter((r) => r.slug === 'learned-always-alpha' && r.action === 'reactivate').pop();
  runCli(HOME, ['rollback', alphaLater.id]);
  const rb3 = runCli(HOME, ['rollback', alphaApprove.id]);
  check('rollback approve (rule) -> gone from AGENTS.md', rb3.code === 0 && !fs.readFileSync(agentsMd, 'utf8').includes('learned-always-alpha') && fs.readFileSync(agentsMd, 'utf8').includes('learned-always-beta'), rb3.out);

  const pinRow = store.readAudit(HOME).find((r) => r.action === 'pin');
  runCli(HOME, ['rollback', pinRow.id]);
  check('rollback pin -> unpinned', store.readState(HOME).items['learned-sb'].pinned === false);

  const [delta] = seedRows(HOME, [ruleRow('Always delta')]);
  const dismissOut = runCli(HOME, ['dismiss', delta.id]).out;
  const dismissId = /audit (A\d+)/.exec(dismissOut)[1];
  runCli(HOME, ['rollback', dismissId]);
  check('rollback dismiss -> pending again', store.readSuggestions(HOME).find((x) => x.id === delta.id).status === 'pending');
  const missed = runCli(HOME, ['rollback', 'A99999']);
  check('an unknown audit row is refused', missed.code === 1);

  // Last rule gone -> the section goes too; the rest of AGENTS.md stays.
  for (const slug of Object.keys(store.readState(HOME).items)) {
    const row = store.readAudit(HOME).filter((r) => r.slug === slug && ['approve'].includes(r.action)).pop();
    const later = store.readAudit(HOME).filter((r) => r.slug === slug && r.action !== 'approve' && r.action !== 'rollback');
    for (const l of later.reverse()) runCli(HOME, ['rollback', l.id]);
    runCli(HOME, ['rollback', row.id]);
  }
  const md = fs.existsSync(agentsMd) ? fs.readFileSync(agentsMd, 'utf8') : '';
  check('no live rules -> no learned section left in AGENTS.md', !md.includes(store.AGENTS_MARKER), md);
}

{
  const HOME = newHome();
  seedRows(HOME, [skillRow('learned-zeta')]);
  runCli(HOME, ['approve', 'L1']);
  runCli(HOME, ['curate'], NOW + 100 * DAY);
  seedRows(HOME, [skillRow('learned-zeta')]);
  runCli(HOME, ['approve', 'L2']);
  const items = store.readState(HOME).items;
  check('slug held by an archived item is not reused', items['learned-zeta'].status === 'archived' && items['learned-zeta-2'] && items['learned-zeta-2'].status === 'active', Object.keys(items).join(','));
  const firstApprove = store.readAudit(HOME).find((r) => r.action === 'approve' && r.suggestion === 'L1');
  const r = runCli(HOME, ['rollback', firstApprove.id]);
  check('rolling back the old approval leaves the newer item alone', r.code === 1 && fs.existsSync(items['learned-zeta-2'].path) && store.readState(HOME).items['learned-zeta-2'].status === 'active', r.out);
}

// ---------------------------------------------------------------- SessionStart surfacing

{
  const HOME = newHome();
  const rule = (text) => ({ kind: 'rule', text, context: null, scope: 'global', evidence: [] });
  check('no pending -> session-start prints nothing', runCli(HOME, ['session-start']).out === '');
  seedRows(HOME, [rule('Always one'), rule('Always two'), rule('Always three')], NOW, 's');
  const out = runCli(HOME, ['session-start']).out.trim().split('\n');
  check('session-start: at most 2 [Learn] lines', out.length === 2 && out.every((l) => l.startsWith('[Learn] L')), out.join(' | '));
  check('[Learn] line carries approve and dismiss commands', out[0].includes('~/.codex/bin/my-codex-learn approve L1') && out[0].includes('~/.codex/bin/my-codex-learn dismiss L1'));
  check('[Learn] line notes the rest', out[1].includes('+1 more'));
  const st = store.readState(HOME);
  check('session-start ran the weekly curate', !!st.last_curate_at);
  store.writeState(HOME, Object.assign({}, st, { last_curate_at: new Date(NOW - 3 * DAY).toISOString() }));
  runCli(HOME, ['session-start']);
  check('weekly curate skipped within 7 days', store.readState(HOME).last_curate_at === new Date(NOW - 3 * DAY).toISOString());

  // Through the real session-start.sh, with network installs stubbed; a
  // session marked at Stop is reviewed here and surfaces in the same output.
  const PROJECT = fs.mkdtempSync(path.join(ROOT, 'proj-'));
  const stubBin = fs.mkdtempSync(path.join(ROOT, 'bin-'));
  for (const tool of ['ast-grep']) fs.writeFileSync(path.join(stubBin, tool), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  fs.writeFileSync(path.join(stubBin, 'npm'), '#!/bin/sh\nexit 1\n', { mode: 0o755 });
  fs.mkdirSync(path.join(HOME, '.codex', 'skills', 'pdf'), { recursive: true });
  fs.mkdirSync(path.join(HOME, '.codex', 'skills', 'docx'), { recursive: true });
  fs.writeFileSync(path.join(HOME, '.codex', '.my-codex-update-check'), new Date().toISOString().slice(0, 10) + '\n');
  const HOME2 = newHome();
  for (const dir of ['.codex', '.config']) fs.cpSync(path.join(HOME, dir), path.join(HOME2, dir), { recursive: true });
  const env = Object.assign({}, process.env, { HOME: HOME2, USERPROFILE: HOME2, PATH: `${stubBin}${path.delimiter}${process.env.PATH}` });
  const rollout = writeRollout([started('t1'), userLine('Fix the build'), agentLine(), started('t2'), userLine('From now on run the tests before you commit.'), agentLine()]);
  cp.spawnSync('node', [REVIEW, 'mark'], { env, encoding: 'utf8', input: JSON.stringify({ session_id: 'prev', transcript_path: rollout }) });
  const r = cp.spawnSync('bash', [path.join(HOOKS, 'session-start.sh')], { cwd: PROJECT, env, encoding: 'utf8', input: '{}' });
  const lines = r.stdout.trim().split('\n').filter(Boolean);
  let ctx = '';
  let doc = null;
  try { doc = JSON.parse(r.stdout); ctx = doc.hookSpecificOutput.additionalContext; } catch { /* checked below */ }
  check('session-start.sh stays exactly one JSON document with hookEventName', lines.length === 1 && doc && doc.hookSpecificOutput.hookEventName === 'SessionStart' && ctx !== '', r.stdout.slice(0, 300));
  const learnLines = ctx.split('\n').filter((l) => l.startsWith('[Learn]'));
  check('session-start.sh injects <= 2 [Learn] lines, each on its own line', learnLines.length === 2, JSON.stringify(ctx.slice(-400)));
  check('session-start.sh reviewed the marked session without queueing a rule', !fs.existsSync(review.markerPath(HOME2, 'prev')) && !store.readSuggestions(HOME2).some((x) => x.session === 'prev'));

  // The same hook mirrors a rule my-claude approved, into learned-rules and AGENTS.md.
  const HOME3 = newHome();
  fs.cpSync(path.join(HOME2, '.codex'), path.join(HOME3, '.codex'), { recursive: true });
  putState(HOME3, [claudeItem('learned-name-temp-files')]);
  const r3 = cp.spawnSync('bash', [path.join(HOOKS, 'session-start.sh')], { cwd: PROJECT, env: Object.assign({}, env, { HOME: HOME3, USERPROFILE: HOME3 }), encoding: 'utf8', input: '{}' });
  check('session-start.sh mirrors a shared rule and renders it into AGENTS.md', r3.status === 0 && fs.existsSync(path.join(HOME3, '.codex', 'learned-rules', 'learned-name-temp-files.md'))
    && fs.readFileSync(path.join(HOME3, '.codex', 'AGENTS.md'), 'utf8').includes('- Name every temp file after its test. (`learned-name-temp-files`)'), r3.stderr);
}

// ---------------------------------------------------------------- rules shared with my-claude

{
  const RULES = (home) => path.join(home, '.codex', 'learned-rules');
  const MD = (home) => path.join(home, '.codex', 'AGENTS.md');
  const slug = 'learned-name-temp-files';

  const HOME = newHome();
  putState(HOME, [claudeItem(slug), claudeItem('learned-no-targets', { targets: undefined })]);
  const s1 = runCli(HOME, ['sync']);
  const file = path.join(RULES(HOME), `${slug}.md`);
  const text = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : '';
  check('shared: a Claude-approved item is mirrored into learned-rules', s1.code === 0 && text !== '' && /created/.test(s1.out), s1.out);
  check('shared: the copy carries my-claude\'s provenance and the targets line', text.startsWith('---') && text.includes('\nsource: learning-loop\n') && text.includes(`\n# Learned rule: ${slug}\n`)
    && text.includes('\ntargets: ["claude","codex"]\n') && text.includes('- Name every temp file after its test.') && text.includes('> tmp files should be named like the test'), text);
  check('shared: it is in the AGENTS.md section', fs.readFileSync(MD(HOME), 'utf8').includes('- Name every temp file after its test. (`learned-name-temp-files`)'));
  check('shared: an item without targets keeps today\'s behaviour (not mirrored)', !fs.existsSync(path.join(RULES(HOME), 'learned-no-targets.md')));
  check('shared: the mirror is audited as sync', store.readAudit(HOME).some((r) => r.action === 'sync' && r.slug === slug && r.harness === 'codex'));
  const syncAudit = store.readAudit(HOME).find((r) => r.action === 'sync');
  check('shared: a sync row cannot be rolled back', runCli(HOME, ['rollback', syncAudit.id]).code === 1);
  const again = runCli(HOME, ['sync']);
  check('shared: a second sync changes nothing', /in sync/.test(again.out) && store.readAudit(HOME).filter((r) => r.action === 'sync').length === 1, again.out);
  check('shared: list shows the item as shared', /learned-name-temp-files .*shared \(claude\)/.test(runCli(HOME, ['list']).out));

  // A changed text is repaired, in the file and in AGENTS.md.
  putState(HOME, [claudeItem(slug, { text: 'Name each temp file after its test.' })]);
  const s2 = runCli(HOME, ['sync']);
  check('shared: a changed text is repaired', /repaired/.test(s2.out) && fs.readFileSync(file, 'utf8').includes('- Name each temp file after its test.')
    && fs.readFileSync(MD(HOME), 'utf8').includes('- Name each temp file after its test.') && !fs.readFileSync(MD(HOME), 'utf8').includes('every temp file'));

  // A stale item stays; an archived one is moved.
  putState(HOME, [claudeItem(slug, { status: 'stale', text: 'Name each temp file after its test.' })]);
  runCli(HOME, ['sync']);
  check('shared: a stale item stays in place and in AGENTS.md', fs.existsSync(file) && fs.readFileSync(MD(HOME), 'utf8').includes(slug));
  putState(HOME, [claudeItem(slug, { status: 'archived' })]);
  runCli(HOME, ['sync']);
  check('shared: an archived item is archived here too and leaves AGENTS.md', !fs.existsSync(file) && !fs.readFileSync(MD(HOME), 'utf8').includes(slug)
    && fs.readdirSync(store.learningPaths(HOME).archive, { recursive: true }).some((f) => String(f).endsWith(`${slug}.md`)));

  // Rollback on the Claude side removes the item from the state: both copies go.
  const HOME2 = newHome();
  putState(HOME2, [claudeItem(slug)]);
  runCli(HOME2, ['sync']);
  putState(HOME2, []);
  const s3 = runCli(HOME2, ['sync']);
  check('shared: an item gone from the state is archived and leaves AGENTS.md', /archived/.test(s3.out) && !fs.existsSync(path.join(RULES(HOME2), `${slug}.md`)) && !fs.readFileSync(MD(HOME2), 'utf8').includes(store.AGENTS_MARKER), s3.out);

  // A user's file with the same name is never touched, nor rendered.
  const HOME3 = newHome();
  const mine = '# My own note\n\n- Keep this exactly.\n';
  store.writeAtomic(path.join(RULES(HOME3), `${slug}.md`), mine);
  store.writeAtomic(path.join(RULES(HOME3), 'learned-plain-gone.md'), '---\nsource: learning-loop\n---\n\n# Learned rule: learned-plain-gone\n\n- No targets line.\n');
  putState(HOME3, [claudeItem(slug)]);
  runCli(HOME3, ['sync']);
  check('shared: a user-written file with the same name is left alone', fs.readFileSync(path.join(RULES(HOME3), `${slug}.md`), 'utf8') === mine);
  check('shared: a user-written file is not rendered into AGENTS.md', !fs.existsSync(MD(HOME3)) || !fs.readFileSync(MD(HOME3), 'utf8').includes('Keep this exactly'));
  putState(HOME3, []);
  runCli(HOME3, ['sync']);
  check('shared: the sweep leaves a file without our targets line or provenance', fs.existsSync(path.join(RULES(HOME3), `${slug}.md`)) && fs.existsSync(path.join(RULES(HOME3), 'learned-plain-gone.md')));

  // An unreadable state file changes nothing.
  const HOME4 = newHome();
  putState(HOME4, [claudeItem(slug)]);
  runCli(HOME4, ['sync']);
  const snapshot = [path.join(RULES(HOME4), `${slug}.md`), MD(HOME4)].map((f) => fs.readFileSync(f, 'utf8'));
  fs.writeFileSync(store.learningPaths(HOME4).items, '{ not json');
  const auditBefore = fs.readFileSync(store.learningPaths(HOME4).audit, 'utf8');
  for (const cmd of [['sync'], ['sync-agents'], ['session-start'], ['curate']]) runCli(HOME4, cmd);
  check('shared: an unreadable state file changes nothing', [path.join(RULES(HOME4), `${slug}.md`), MD(HOME4)].every((f, i) => fs.readFileSync(f, 'utf8') === snapshot[i])
    && fs.readFileSync(store.learningPaths(HOME4).audit, 'utf8') === auditBefore);

  // Codex approval writes the shared fields; a hand edit of its own file survives.
  const HOME5 = newHome();
  seedRows(HOME5, [ruleRow('tabs not spaces, please')]);
  runCli(HOME5, ['approve', 'L1', '--as', 'Indent with tabs.']);
  const item = store.readState(HOME5).items['learned-indent-with-tabs'];
  check('codex approval writes the shared fields', item && item.kind === 'rule' && item.harness === 'codex' && JSON.stringify(item.targets) === '["claude","codex"]'
    && item.text === 'Indent with tabs.' && item.source_text === 'tabs not spaces, please' && !!item.approved_at, JSON.stringify(item));
  const own = fs.readFileSync(item.path, 'utf8');
  check('codex approval: the rule file has the shared frontmatter', own.includes('\ntargets: ["claude","codex"]\n') && own.includes('source: learning-loop') && store.ownedRule(item.path, item.slug) === own);
  const approvedWithoutAs = (seedRows(HOME5, [ruleRow('Quote me as written')]), runCli(HOME5, ['approve', 'L2']), store.readState(HOME5).items['learned-quote-me-as-written']);
  check('codex approval without --as: text is the original sentence', approvedWithoutAs && approvedWithoutAs.text === 'Quote me as written' && approvedWithoutAs.source_text === 'Quote me as written');
  fs.writeFileSync(item.path, own.replace('- Indent with tabs.', '- Indent with tabs, always.'));
  runCli(HOME5, ['sync']);
  check('codex-approved rule: a hand edit survives sync', fs.readFileSync(item.path, 'utf8').includes('- Indent with tabs, always.'));
  check('codex-approved rule: the edit is what AGENTS.md renders', fs.readFileSync(MD(HOME5), 'utf8').includes('- Indent with tabs, always. (`learned-indent-with-tabs`)'));
  const rollbackOwn = runCli(HOME5, ['rollback', store.readAudit(HOME5).find((r) => r.action === 'approve' && r.slug === item.slug).id]);
  check('rollback on the Codex side archives the file and drops it from AGENTS.md', rollbackOwn.code === 0 && !fs.existsSync(item.path) && !fs.readFileSync(MD(HOME5), 'utf8').includes('indent-with-tabs'), rollbackOwn.out);

  // The cap counts a shared item once.
  const HOME6 = newHome();
  const capItems = [];
  for (let i = 0; i < 19; i++) {
    const f = path.join(RULES(HOME6), `learned-r${i}.md`);
    store.writeAtomic(f, '# r\n\n- Rule r\n');
    capItems.push({ slug: `learned-r${i}`, kind: 'rule', status: 'active', path: f, approved_at: new Date(NOW).toISOString(), harness: 'codex' });
  }
  capItems.push(claudeItem(slug));
  putState(HOME6, capItems);
  runCli(HOME6, ['sync']);
  check('cap: a shared item counts once (19 own + 1 shared = 20/20)', /20\/20 live/.test(runCli(HOME6, ['list']).out));
  seedRows(HOME6, [ruleRow('Always one more')]);
  check('cap: the 21st live item is refused', runCli(HOME6, ['approve', 'L1']).code === 1);
  const withoutShared = store.readState(HOME6);
  delete withoutShared.items[slug];
  store.writeState(HOME6, withoutShared);
  check('cap: with the shared item gone there is room again', runCli(HOME6, ['approve', 'L1']).code === 0);
}

// ---------------------------------------------------------------- interop with the state file my-claude writes (checked-in fixture)

{
  const HOME = newHome();
  store.writeAtomic(store.learningPaths(HOME).items, fs.readFileSync(path.join(__dirname, 'fixtures', 'learning-items-claude.json'), 'utf8'));
  const r = runCli(HOME, ['sync']);
  const rules = path.join(HOME, '.codex', 'learned-rules');
  const names = fs.existsSync(rules) ? fs.readdirSync(rules).sort() : [];
  check('interop: active and stale shared rules are mirrored, archived and unshared ones are not', names.join(',') === 'learned-name-temp-files.md,learned-stale-example-rule.md', `${names.join(',')} ${r.out}`);
  const text = fs.readFileSync(path.join(rules, 'learned-name-temp-files.md'), 'utf8');
  check('interop: the mirrored file has the contract frontmatter, heading, text and quote', text.startsWith('---\n') && text.includes('\nsource: learning-loop\n') && text.includes('\n# Learned rule: learned-name-temp-files\n')
    && text.includes('\ntargets: ["claude","codex"]\n') && text.includes('\ndate: 2026-05-02\n') && text.includes('\n- Name every temp file after the test that creates it.\n') && text.includes('\n> temp files should carry the name of their test\n'), text);
  const md = fs.readFileSync(path.join(HOME, '.codex', 'AGENTS.md'), 'utf8');
  check('interop: AGENTS.md renders both live rules in approval order, none of the others', md.indexOf('learned-stale-example-rule') < md.indexOf('learned-name-temp-files') && !md.includes('archived-example') && !md.includes('claude-only'), md);
  const before = fs.readFileSync(store.learningPaths(HOME).items, 'utf8');
  runCli(HOME, ['curate'], NOW);
  const after = store.readState(HOME);
  check('interop: curate reactivates the stale rule and archives nothing', after.items['learned-stale-example-rule'].status === 'active' && after.items['learned-name-temp-files'].status === 'active' && after.items['learned-archived-example-rule'].status === 'archived' && before.length > 0);
  check('interop: the other harness\'s fields survive our writes', after.items['learned-name-temp-files'].text === 'Name every temp file after the test that creates it.' && after.items['learned-name-temp-files'].harness === 'claude' && JSON.stringify(after.items['learned-name-temp-files'].targets) === '["claude","codex"]');
}

// ---------------------------------------------------------------- CLI entry + hook registration

{
  const HOME = newHome();
  const env = Object.assign({}, process.env, { HOME, USERPROFILE: HOME });
  const r = cp.spawnSync('bash', [BIN, 'list'], { cwd: ROOT, env, encoding: 'utf8' });
  check('bin/my-codex-learn list works', r.status === 0 && r.stdout.includes('No pending suggestions.'), r.stdout + r.stderr);
  const u = cp.spawnSync('bash', [BIN, 'bogus'], { cwd: ROOT, env, encoding: 'utf8' });
  check('unknown command -> usage, exit 1', u.status === 1 && u.stdout.includes('Usage: my-codex-learn'));
  const hooksJson = JSON.parse(fs.readFileSync(path.join(HOOKS, 'hooks.json'), 'utf8')).hooks;
  check('learning-review.js mark registered on Stop', (hooksJson.Stop || []).some((g) => g.hooks.some((h) => h.command === 'node "$HOME/.codex/hooks/learning-review.js" mark')));
  const installSh = fs.readFileSync(path.join(REPO_ROOT, 'install.sh'), 'utf8');
  check('install.sh copies and manifests the learning hooks and the CLI', ['learning-store.js', 'learning-review.js', 'learning-cli.js'].every((f) => new RegExp(`for _loop_hook in [^\\n]*${f}`).test(installSh))
    && installSh.includes('cp "$REPO_ROOT/bin/my-codex-learn" "$CODEX_ROOT/bin/my-codex-learn"') && installSh.includes('add_manifest_entry "bin/my-codex-learn"'));
}

check('nothing was written to the real home', !fs.existsSync(path.join(os.homedir(), '.config', 'agent-harness', 'learning-audit.jsonl'))
  || fs.statSync(path.join(os.homedir(), '.config', 'agent-harness', 'learning-audit.jsonl')).mtimeMs < NOW - 1000);

fs.rmSync(ROOT, { recursive: true, force: true });

const failed = results.filter((ok) => !ok).length;
console.log(failed ? `${failed} FAILED` : 'ALL PASSED');
process.exit(failed ? 1 : 0);
