#!/usr/bin/env bash
# Regression test: gstack's setup turned its skill_contracts Codex hook (the Stop
# hook) off by default in 1.113. install.sh keeps it on through
# gstack_skill_contracts_default, unless the user already chose: a
# GSTACK_SKILL_CONTRACTS in the environment or a stored skill_contracts value in
# gstack's config (either one wins, "off" included).
#
# `bash tests/gstack-skill-contracts-default.test.sh`
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_SH="$REPO_ROOT/install.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT:?}"' EXIT

# Extract the function straight out of install.sh so this test tracks the real one.
FUNC_SRC="$(sed -n '/^gstack_skill_contracts_default() {/,/^}/p' "$INSTALL_SH")"
if [ -z "$FUNC_SRC" ]; then
  echo "FAIL: could not extract gstack_skill_contracts_default() from install.sh" >&2
  exit 1
fi
eval "$FUNC_SRC"

ERRORS=0
check() {
  if [ "$2" = "$3" ]; then
    echo "PASS  $1"
  else
    echo "FAIL  $1 (expected '$3', got '$2')"
    ERRORS=$((ERRORS + 1))
  fi
}

# A stand-in gstack tree whose gstack-config answers `get --stored skill_contracts`.
fake_gstack() {
  local dir="$TMP_ROOT/$1" answer="$2"
  mkdir -p "$dir/bin"
  printf '#!/bin/sh\n[ "$1 $2 $3" = "get --stored skill_contracts" ] || exit 2\nprintf "%%s" "%s"\n' "$answer" > "$dir/bin/gstack-config"
  chmod +x "$dir/bin/gstack-config"
  echo "$dir"
}

unset GSTACK_SKILL_CONTRACTS
check "1. nothing stored, nothing in env -> on" "$(gstack_skill_contracts_default "$(fake_gstack unset unset)")" "on"
check "2. stored off is left to gstack" "$(gstack_skill_contracts_default "$(fake_gstack off off)")" ""
check "3. stored on is left to gstack" "$(gstack_skill_contracts_default "$(fake_gstack on on)")" ""
check "4. unreadable config is left to gstack" "$(gstack_skill_contracts_default "$(fake_gstack unreadable unreadable)")" ""
check "5. empty answer (old gstack) -> on" "$(gstack_skill_contracts_default "$(fake_gstack empty "")")" "on"
check "6. no gstack-config at all -> on" "$(gstack_skill_contracts_default "$TMP_ROOT/missing")" "on"
GSTACK_SKILL_CONTRACTS=off
check "7. env off is not overridden" "$(gstack_skill_contracts_default "$(fake_gstack unset2 unset)")" ""
unset GSTACK_SKILL_CONTRACTS

# The call to gstack's setup carries the result, and still honours an env value.
if grep -qE 'GSTACK_SKILL_CONTRACTS="\$\{gstack_contracts:-\$\{GSTACK_SKILL_CONTRACTS:-\}\}".*\./setup --host codex' "$INSTALL_SH"; then
  check "8. install.sh passes it to ./setup --host codex" "yes" "yes"
else
  check "8. install.sh passes it to ./setup --host codex" "no" "yes"
fi

if [ "$ERRORS" -ne 0 ]; then
  echo "$ERRORS check(s) failed"
  exit 1
fi
echo "All checks passed"
