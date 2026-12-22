#!/usr/bin/env bash
#
# skill-allowlists.sh — single source of truth for which upstream skills and
# agents install.sh actually installs.
#
# Sourced by install.sh; defines variables only, executes nothing. Names are
# whitespace-separated and contain no spaces, so callers iterate with:
#
#   for name in $ECC_SKILL_ALLOWLIST; do ... done
#
# Anything not listed here is never copied. That is deliberate: the upstreams
# ship far more than this stack needs, and unlisted skills are dead weight in
# every session's context.
#
# The ECC/gstack/superpowers lists are mirrored verbatim from the sibling
# my-claude repo (scripts/skill-allowlists.sh) so both installers surface the
# same upstream surface. Keep them in sync — edit there first, copy here.

# ── ECC (everything-claude-code) skills ──
# Kept: a skill used in the last 90 days of Codex sessions, or one that Boss,
# hooks/routing-map.json or an installed hook names. Everything else upstream
# stays out; the retired names are listed in $RETIRED_ECC_SKILLS below so an
# older install loses them.
#
# This is the DEFAULT lane (14 skills). The web/UI lane lives separately in
# $ECC_SKILL_OPTIONAL_WEB below and is installed only when asked for, because
# every installed skill spends fixed context on its description in every
# session — Codex truncates the descriptions once the skills budget is hit.
ECC_SKILL_ALLOWLIST="
ai-regression-testing
api-design
architecture-decision-records
click-path-audit
code-tour
codebase-onboarding
coding-standards
context-budget
deep-research
documentation-lookup
exa-search
hexagonal-architecture
prompt-optimizer
security-scan
"

# ── ECC optional lane: web / UI front-end ──
# Installed only with `install.sh --skills=web` (or MY_CODEX_SKILLS=web); the
# choice is persisted in ~/.codex/enabled-skill-lanes.txt so re-running the
# installer keeps it. Split out of $ECC_SKILL_ALLOWLIST because a Codex CLI
# session pays for every skill description up front, and a backend/agent-work
# install never routes to these.
ECC_SKILL_OPTIONAL_WEB="
accessibility
bun-runtime
e2e-testing
frontend-a11y
frontend-patterns
motion-advanced
motion-foundations
motion-patterns
nestjs-patterns
nextjs-turbopack
nuxt4-patterns
react-patterns
react-performance
react-testing
ui-to-vue
vite-patterns
vue-patterns
windows-desktop-e2e
"

# ── ECC rule sets ──
# Mirrored from my-claude for parity. my-codex does not install ECC rules
# (Codex CLI has no ~/.codex/rules loader), so nothing reads this yet; it is
# kept so the two allowlist files stay diffable.
ECC_RULES_ALLOWLIST="
common
java
kotlin
nuxt
python
react
typescript
vue
web
"

# ── gstack skills ──
# The 15 skills Boss P0 routing depends on (review, QA, ship, safety). Current gstack setup owns its Codex
# skill surface; this list is the narrow fallback when bun/setup is unavailable.
# The full checkout lives outside the recursively scanned skills root.
# install.sh matches these names against the frontmatter name of each skill
# setup generates for Codex. gstack names its shipping skill gstack-ship in
# every prefix mode (upstream #4775) while the folder stays ship/, so this list
# says gstack-ship where my-claude's, which lists folders, says ship. The no-bun
# fallback links folders by these names and so has no shipping skill.
GSTACK_SKILL_ALLOWLIST="
browse
canary
careful
document-release
freeze
gstack-ship
guard
land-and-deploy
plan-eng-review
qa
qa-only
review
setup-browser-cookies
setup-deploy
unfreeze
"

# ── Retired skills ──
# Names this repo used to install and no longer does. install.sh's
# remove_retired_skills deletes an installed copy of one of these only when it
# is provably ours (see that function); a same-named skill the user made stays.
# Never remove a name from these lists while an install that carried it can
# still exist; append new retirements instead.
RETIRED_ECC_SKILLS="
agent-architecture-audit
agent-harness-construction
agent-introspection-debugging
agent-self-evaluation
api-connector-builder
backend-patterns
benchmark-optimization-loop
content-hash-cache-pattern
continuous-learning-v2
cost-aware-llm-pipeline
database-migrations
deployment-patterns
django-celery
django-patterns
django-security
django-tdd
django-verification
docker-patterns
error-handling
eval-harness
fastapi-patterns
generating-python-installer
github-ops
inherit-legacy-style
iterative-retrieval
java-coding-standards
jpa-patterns
kotlin-coroutines-flows
kotlin-exposed-patterns
kotlin-ktor-patterns
kotlin-patterns
kotlin-testing
kubernetes-patterns
latency-critical-systems
mcp-server-patterns
mysql-patterns
postgres-patterns
prisma-patterns
python-patterns
python-testing
redis-patterns
regex-vs-llm-structured-text
repo-scan
springboot-patterns
springboot-security
springboot-tdd
springboot-verification
"
# gstack skills are also retired under setup's gstack-<name> alias.
RETIRED_GSTACK_SKILLS="
autoplan
plan-ceo-review
plan-design-review
plan-devex-review
design-consultation
design-review
benchmark
retro
office-hours
"

# ── omx (oh-my-codex) agents ──
# prompts/*.md converted to ~/.codex/agents/*.toml (designer is Boss's design
# route). Only the lanes
# templates/codex-AGENTS.md advertises are converted; the rest of omx's 37
# prompts duplicate codex-agents/core+omo or were never spawned.
OMX_AGENT_ALLOWLIST="
executor
planner
architect
test-engineer
security-reviewer
code-reviewer
debugger
designer
"

# ── superpowers skills ──
# Installed as a whole except these; dispatching-parallel-agents duplicates the
# Boss delegation path this repo already owns.
SUPERPOWERS_SKILL_EXCLUDE="
dispatching-parallel-agents
"

# ── archify (diagram skill) ──
# Single upstream skill, tag-pinned rather than branch-tracked: install.sh copies
# $ARCHIFY_SKILL_SUBDIR out of the submodule at $ARCHIFY_PINNED_TAG. Kept here so
# check-dangling-refs.sh counts `archify` as installable when boss.toml routes to it.
ARCHIFY_SKILL_NAME="archify"
ARCHIFY_SKILL_SUBDIR="archify"
ARCHIFY_PINNED_TAG="v3.4.0"
