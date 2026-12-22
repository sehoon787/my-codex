#!/usr/bin/env bash
# Regression test: install.sh's remove_retired_skills deletes an installed copy
# of a retired skill only when it is provably ours (listed by the previous
# manifest, or a symlink into $CODEX_ROOT/vendor/gstack), and leaves a skill the
# user made under the same name alone.
#
# `bash tests/retired-skills.test.sh`
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_SH="$REPO_ROOT/install.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT:?}"' EXIT

# Extract the function straight out of install.sh so this test tracks the real one.
FUNC_SRC="$(sed -n '/^remove_retired_skills() {/,/^}/p' "$INSTALL_SH")"
if [ -z "$FUNC_SRC" ]; then
  echo "FAIL: could not extract remove_retired_skills() from install.sh" >&2
  exit 1
fi
eval "$FUNC_SRC"
# shellcheck source=../scripts/skill-allowlists.sh
. "$REPO_ROOT/scripts/skill-allowlists.sh"

ERRORS=0
check() {
  if [ "$2" = "yes" ]; then
    echo "PASS  $1"
  else
    echo "FAIL  $1"
    ERRORS=$((ERRORS + 1))
  fi
}
exists() { [ -e "$1" ] || [ -L "$1" ] && echo yes || echo no; }
gone() { [ -e "$1" ] || [ -L "$1" ] && echo no || echo yes; }

CODEX_ROOT="$TMP_ROOT/.codex"
SKILLS="$CODEX_ROOT/skills"
GSTACK="$CODEX_ROOT/vendor/gstack"
mkdir -p "$SKILLS" "$GSTACK/.agents/skills/gstack-autoplan" "$GSTACK/.agents/skills/gstack-retro" \
  "$GSTACK/.agents/skills/gstack-review" "$TMP_ROOT/elsewhere/office-hours"

# Manifest-owned retired skills (ecc and gstack), plus a kept one the manifest lists.
for n in backend-patterns plan-ceo-review coding-standards; do
  mkdir -p "$SKILLS/$n"; echo "---" > "$SKILLS/$n/SKILL.md"
done
# Retired gstack links that no manifest lists: only the target decides.
ln -s "$GSTACK/.agents/skills/gstack-autoplan" "$SKILLS/gstack-autoplan"
ln -s "../vendor/gstack/.agents/skills/gstack-retro" "$SKILLS/retro"
ln -s "$GSTACK/.agents/skills/gstack-review" "$SKILLS/review"
# What the user made under a retired name: a directory, a link elsewhere, and a
# directory named like the alias gstack setup creates.
mkdir -p "$SKILLS/python-patterns" "$SKILLS/design-review"
echo "mine" > "$SKILLS/python-patterns/SKILL.md"
ln -s "$TMP_ROOT/elsewhere/office-hours" "$SKILLS/office-hours"
mkdir -p "$SKILLS/gstack-design-review"
echo "mine" > "$SKILLS/gstack-design-review/SKILL.md"
# A link whose target climbs out of vendor/gstack by text only.
ln -s "$GSTACK/../../elsewhere/office-hours-2" "$SKILLS/gstack-office-hours"

printf 'skills/backend-patterns\nskills/plan-ceo-review\nskills/coding-standards\n' > "$TMP_ROOT/manifest.txt"

remove_retired_skills "$TMP_ROOT/manifest.txt" > "$TMP_ROOT/out.txt"

check "1. manifest-owned retired ecc skill is removed" "$(gone "$SKILLS/backend-patterns")"
check "2. manifest-owned retired gstack skill is removed" "$(gone "$SKILLS/plan-ceo-review")"
check "3. a kept skill the manifest lists is not touched" "$(exists "$SKILLS/coding-standards/SKILL.md")"
check "4. retired gstack-prefixed symlink into vendor/gstack is removed" "$(gone "$SKILLS/gstack-autoplan")"
check "5. retired unprefixed symlink into vendor/gstack (relative) is removed" "$(gone "$SKILLS/retro")"
check "6. the vendored link target stays" "$(exists "$GSTACK/.agents/skills/gstack-retro")"
check "7. a symlink into vendor/gstack with a kept name is not touched" "$(exists "$SKILLS/review")"
check "8. user-made directory with a retired name survives" "$(exists "$SKILLS/python-patterns/SKILL.md")"
check "9. user-made directory named like a retired gstack alias survives" "$(exists "$SKILLS/gstack-design-review/SKILL.md")"
check "10. user symlink to another place survives" "$(exists "$SKILLS/office-hours")"
check "11. the link target of that user symlink survives" "$(exists "$TMP_ROOT/elsewhere/office-hours")"
check "12. a link that climbs out of vendor/gstack survives" "$(exists "$SKILLS/gstack-office-hours")"
check "13. user directory with a retired name is not reported removed" "$(grep -q 'python-patterns' "$TMP_ROOT/out.txt" && echo no || echo yes)"

# No previous manifest: the symlink rule still applies, nothing else is removed.
ln -s "$GSTACK/.agents/skills/gstack-autoplan" "$SKILLS/autoplan"
mkdir -p "$SKILLS/benchmark-optimization-loop"
remove_retired_skills "$TMP_ROOT/no-such-manifest.txt" > /dev/null
check "14. without a manifest a vendor/gstack link is still removed" "$(gone "$SKILLS/autoplan")"
check "15. without a manifest an unlisted directory survives" "$(exists "$SKILLS/benchmark-optimization-loop")"

if [ "$ERRORS" -eq 0 ]; then
  echo "ALL PASSED"
  exit 0
fi
echo "$ERRORS FAILED"
exit 1
