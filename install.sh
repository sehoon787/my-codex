#!/usr/bin/env bash
# my-codex full installer -- installs agents and skills for OpenAI Codex CLI
# Usage:
#   bash install.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$SCRIPT_DIR"

# NOTE: scripts/model-tiers.sh and scripts/skill-allowlists.sh are sourced AFTER
# the bootstrap check below — in pipe mode (bash < install.sh) SCRIPT_DIR is the
# caller's cwd, and the bootstrap re-exec from a real checkout must run before
# any repo file is read.

resolve_windows_home() {
  local raw_path="${1:-}" drive rest candidate
  [ -n "$raw_path" ] || return 1

  case "$raw_path" in
    /mnt/*|/c/*|/[A-Za-z]/*)
      printf '%s' "$raw_path"
      return 0
      ;;
    [A-Za-z]:\\*)
      if command -v cygpath >/dev/null 2>&1; then
        cygpath -u "$raw_path" 2>/dev/null && return 0
      fi
      drive="$(printf '%s' "${raw_path%%:*}" | tr '[:upper:]' '[:lower:]')"
      rest="${raw_path#?:}"
      rest="${rest//\\//}"
      for candidate in "/mnt/$drive$rest" "/$drive$rest"; do
        if [ -d "$candidate" ]; then
          printf '%s' "$candidate"
          return 0
        fi
      done
      printf '/mnt/%s%s' "$drive" "$rest"
      return 0
      ;;
  esac

  return 1
}

if [ -n "${USERPROFILE:-}" ]; then
  _windows_home="$(resolve_windows_home "$USERPROFILE" 2>/dev/null || true)"
  if [ -n "$_windows_home" ]; then
    HOME="$_windows_home"
    export HOME
  fi
fi

bootstrap_into_real_repo() {
  local bootstrap_source="${MY_CODEX_BOOTSTRAP_REPO:-https://github.com/sehoon787/my-codex.git}"
  local bootstrap_root
  bootstrap_root="$(mktemp -d)"

  echo "[bootstrap] Installer was not launched from a my-codex checkout."
  echo "[bootstrap] Fetching a real repository checkout from: $bootstrap_source"

  if [ -d "$bootstrap_source" ] && [ -f "$bootstrap_source/install.sh" ]; then
    cp -R "$bootstrap_source"/. "$bootstrap_root"/
    rm -rf "$bootstrap_root/.tmp-install-tests" 2>/dev/null || true
  else
    git clone --depth 1 "$bootstrap_source" "$bootstrap_root"
  fi
  export MY_CODEX_BOOTSTRAP_SOURCE="${MY_CODEX_BOOTSTRAP_SOURCE:-bootstrap-reexec}"
  bash "$bootstrap_root/install.sh" "$@"
  local status=$?
  rm -rf "$bootstrap_root"
  exit "$status"
}

if [ ! -f "$REPO_ROOT/scripts/agent-pack-manager.sh" ] || [ ! -f "$REPO_ROOT/templates/codex-AGENTS.md" ]; then
  bootstrap_into_real_repo "$@"
fi

# shellcheck source=scripts/model-tiers.sh
source "$REPO_ROOT/scripts/model-tiers.sh"
# Which upstream skills/agents this installer copies — see scripts/skill-allowlists.sh
# shellcheck source=scripts/skill-allowlists.sh
source "$REPO_ROOT/scripts/skill-allowlists.sh"
# shellcheck source=scripts/verify-installed-tools.sh
source "$REPO_ROOT/scripts/verify-installed-tools.sh"

CODEX_ROOT="$HOME/.codex"
MANIFEST_FILE="$CODEX_ROOT/.my-codex-manifest.txt"
VERSION_FILE="$CODEX_ROOT/.my-codex-version"
VENDOR_REPO_ROOT="$CODEX_ROOT/vendor/my-codex"
TMP_MANIFEST="$(mktemp)"
NODEJS_SHIM_DIR=""
BUN_SHIM_DIR=""
NODE_PLATFORM_CACHE=""
POWERSHELL_CMD=""
WINGET_CMD=""
SELECTOR_STTY_SAVED=""
SELECTOR_CURSOR_HIDDEN=0
SELECTOR_ESCAPE_TAIL=""
# Scratch buffer for every stty read the selector makes. Allocated here, before
# the INT trap exists and long before the menu is drawn, so the interruptible
# region never has to run mktemp — or any other command substitution.
SELECTOR_SCRATCH="$(mktemp)"

# Deliberately re-runnable: `read -n`/`read -s` reinstate the terminal settings
# they saved when the shell unwinds out of an interrupted read, which undoes the
# restore the INT trap just did. Keeping SELECTOR_STTY_SAVED populated is what
# lets the EXIT trap put the cooked settings back afterwards. An empty value
# means the selector never reached raw mode, so skipping the stty is both safe
# and correct — the terminal was never touched.
restore_companion_selector_terminal() {
  if [ -n "$SELECTOR_STTY_SAVED" ]; then
    stty "$SELECTOR_STTY_SAVED" 2>/dev/null || true
  fi
  if [ "$SELECTOR_CURSOR_HIDDEN" = "1" ]; then
    tput cnorm 2>/dev/null || true
    SELECTOR_CURSOR_HIDDEN=0
  fi
}

cleanup() {
  restore_companion_selector_terminal
  rm -f "$TMP_MANIFEST" "$SELECTOR_SCRATCH"
}
trap cleanup EXIT

# ── Upstream helper ──
CLONE_TMPDIR=$(mktemp -d)
cleanup_clone() { restore_companion_selector_terminal; rm -rf "$CLONE_TMPDIR"; rm -f "$TMP_MANIFEST" "$SELECTOR_SCRATCH"; if [ -n "$NODEJS_SHIM_DIR" ] && [ -d "$NODEJS_SHIM_DIR" ]; then rm -rf "$NODEJS_SHIM_DIR"; fi; if [ -n "$BUN_SHIM_DIR" ] && [ -d "$BUN_SHIM_DIR" ]; then rm -rf "$BUN_SHIM_DIR"; fi; }
trap cleanup_clone EXIT
trap 'restore_companion_selector_terminal; exit 130' INT
trap 'restore_companion_selector_terminal; exit 143' TERM

UPSTREAM_DIR=""
# $3 (optional) — git ref to pin the clone fallback to. Only consulted when the
# submodule is unavailable and the tree has to be cloned fresh; a tag-pinned
# upstream must not land on the tip of its default branch.
init_upstream() {
  local name="$1" url="$2" pinned_ref="${3:-}"
  local submod_path="$REPO_ROOT/upstream/$name"
  if [ -d "$submod_path/.git" ] || [ -f "$submod_path/.git" ]; then
    # Use the checked-out (pinned) submodule SHA as-is. Upstream updates land
    # deliberately via update-upstream.yml (PR + security review), never
    # silently at install time.
    UPSTREAM_DIR="$submod_path"
    return 0
  fi
  if git -C "$REPO_ROOT" submodule update --init --depth 1 "upstream/$name" 2>/dev/null; then
    UPSTREAM_DIR="$submod_path"
    return 0
  fi
  echo "  WARNING: submodule init failed for $name, falling back to git clone..."
  UPSTREAM_DIR="$CLONE_TMPDIR/$name"
  if [ -n "$pinned_ref" ]; then
    git clone --depth 1 --branch "$pinned_ref" "$url" "$UPSTREAM_DIR" 2>/dev/null || return 1
  else
    git clone --depth 1 "$url" "$UPSTREAM_DIR" 2>/dev/null || return 1
  fi
}

append_path_once() {
  local candidate="$1"
  [ -n "$candidate" ] || return 1
  [ -d "$candidate" ] || return 1

  case ":$PATH:" in
    *":$candidate:"*) return 0 ;;
  esac

  PATH="$PATH:$candidate"
  export PATH
}

link_windows_node_shims() {
  local candidate="$1"

  [ -f "$candidate/node.exe" ] || return 1

  if [ -z "$NODEJS_SHIM_DIR" ]; then
    NODEJS_SHIM_DIR="$(mktemp -d)"
  fi

  ln -sf "$candidate/node.exe" "$NODEJS_SHIM_DIR/node"
  [ -f "$candidate/npm" ] && ln -sf "$candidate/npm" "$NODEJS_SHIM_DIR/npm"
  [ -f "$candidate/npx" ] && ln -sf "$candidate/npx" "$NODEJS_SHIM_DIR/npx"
  append_path_once "$NODEJS_SHIM_DIR"
}

link_windows_bun_shims() {
  local candidate="$1"

  [ -f "$candidate/bun.exe" ] || return 1

  if [ -z "$BUN_SHIM_DIR" ]; then
    BUN_SHIM_DIR="$(mktemp -d)"
  fi

  ln -sf "$candidate/bun.exe" "$BUN_SHIM_DIR/bun"
  append_path_once "$BUN_SHIM_DIR"
}

ensure_nodejs_on_path() {
  local candidate raw_path unix_path ps_cmd

  if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
    return 0
  fi

  for candidate in \
    "/c/Program Files/nodejs" \
    "/c/Program Files (x86)/nodejs" \
    "/c/nodejs" \
    "/mnt/c/Program Files/nodejs" \
    "/mnt/c/Program Files (x86)/nodejs" \
    "/mnt/c/nodejs"
  do
    [ -d "$candidate" ] || continue
    append_path_once "$candidate"
    if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
      return 0
    fi
    link_windows_node_shims "$candidate" || true
    if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
      return 0
    fi
  done

  ps_cmd="$(find_powershell)"
  if [ -n "$ps_cmd" ] && command -v cygpath >/dev/null 2>&1; then
    while IFS= read -r raw_path; do
      raw_path="${raw_path%$'\r'}"
      [ -n "$raw_path" ] || continue

      unix_path="$(cygpath -u "$raw_path" 2>/dev/null || true)"
      [ -d "$unix_path" ] || continue

      append_path_once "$unix_path"
      if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
        return 0
      fi
      link_windows_node_shims "$unix_path" || true
      if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
        return 0
      fi
    done <<EOF
$( "$ps_cmd" -NoProfile -Command "\$paths=@(); \$machine=[Environment]::GetEnvironmentVariable('Path','Machine'); if(\$machine){\$paths += \$machine -split ';'}; \$user=[Environment]::GetEnvironmentVariable('Path','User'); if(\$user){\$paths += \$user -split ';'}; \$paths | Where-Object { \$_ } | Select-Object -Unique" 2>/dev/null)
EOF
  fi
}

find_powershell() {
  local candidate

  if [ -n "$POWERSHELL_CMD" ]; then
    printf '%s' "$POWERSHELL_CMD"
    return 0
  fi

  for candidate in \
    "$(command -v powershell.exe 2>/dev/null || true)" \
    "$(command -v powershell 2>/dev/null || true)" \
    "/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe" \
    "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe" \
    "/c/Program Files/PowerShell/7/pwsh.exe" \
    "/mnt/c/Program Files/PowerShell/7/pwsh.exe"
  do
    [ -n "$candidate" ] || continue
    if [ -x "$candidate" ] || [ -f "$candidate" ]; then
      POWERSHELL_CMD="$candidate"
      break
    fi
  done

  printf '%s' "$POWERSHELL_CMD"
}

find_winget() {
  local candidate

  if [ -n "$WINGET_CMD" ]; then
    printf '%s' "$WINGET_CMD"
    return 0
  fi

  for candidate in \
    "$(command -v winget 2>/dev/null || true)" \
    "/mnt/c/Users/$(whoami 2>/dev/null || printf '%s' unknown)/AppData/Local/Microsoft/WindowsApps/winget.exe" \
    "/c/Users/$(whoami 2>/dev/null || printf '%s' unknown)/AppData/Local/Microsoft/WindowsApps/winget.exe" \
    /mnt/c/Users/*/AppData/Local/Microsoft/WindowsApps/winget.exe \
    /c/Users/*/AppData/Local/Microsoft/WindowsApps/winget.exe
  do
    [ -n "$candidate" ] || continue
    if [ -x "$candidate" ] || [ -f "$candidate" ]; then
      WINGET_CMD="$candidate"
      break
    fi
  done

  printf '%s' "$WINGET_CMD"
}

get_node_platform() {
  if [ -n "$NODE_PLATFORM_CACHE" ]; then
    printf '%s' "$NODE_PLATFORM_CACHE"
    return 0
  fi

  if command -v node >/dev/null 2>&1; then
    NODE_PLATFORM_CACHE="$(node -p "process.platform" 2>/dev/null || printf 'unknown')"
  else
    NODE_PLATFORM_CACHE="missing"
  fi

  printf '%s' "$NODE_PLATFORM_CACHE"
}

path_for_node() {
  local raw_path="$1" drive tail_path

  if [ "$(get_node_platform)" = "win32" ]; then
    case "$raw_path" in
      /mnt/[A-Za-z]/*)
        drive="${raw_path#/mnt/}"
        drive="${drive%%/*}"
        tail_path="${raw_path#/mnt/$drive/}"
        printf '%s:\\%s' "$(printf '%s' "$drive" | tr '[:lower:]' '[:upper:]')" "$(printf '%s' "$tail_path" | sed 's#/#\\\\#g')"
        return 0
        ;;
      /[A-Za-z]/*)
        drive="${raw_path#/}"
        drive="${drive%%/*}"
        tail_path="${raw_path#/$drive/}"
        printf '%s:\\%s' "$(printf '%s' "$drive" | tr '[:lower:]' '[:upper:]')" "$(printf '%s' "$tail_path" | sed 's#/#\\\\#g')"
        return 0
        ;;
    esac
  fi

  if [ "$(get_node_platform)" = "win32" ] && command -v cygpath >/dev/null 2>&1; then
    cygpath -aw "$raw_path" 2>/dev/null || cygpath -w "$raw_path" 2>/dev/null || printf '%s' "$raw_path"
    return 0
  fi

  printf '%s' "$raw_path"
}

is_windows_host() {
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
  esac

  [ "$(get_node_platform)" = "win32" ]
}

ensure_bun_on_path() {
  local candidate raw_path unix_path ps_cmd

  if command -v bun >/dev/null 2>&1; then
    return 0
  fi

  if [ -n "${BUN_INSTALL:-}" ] && [ -d "$BUN_INSTALL/bin" ]; then
    append_path_once "$BUN_INSTALL/bin"
    link_windows_bun_shims "$BUN_INSTALL/bin" || true
  fi

  if [ -n "${USERPROFILE:-}" ] && command -v cygpath >/dev/null 2>&1; then
    candidate="$(cygpath -u "$USERPROFILE" 2>/dev/null || true)"
    if [ -n "$candidate" ] && [ -d "$candidate/.bun/bin" ]; then
      append_path_once "$candidate/.bun/bin"
      link_windows_bun_shims "$candidate/.bun/bin" || true
    fi
  fi

  for candidate in \
    /mnt/c/Users/*/.bun/bin \
    /c/Users/*/.bun/bin \
    /mnt/c/Users/*/AppData/Local/Microsoft/WinGet/Packages/Oven-sh.Bun*/bun-windows-* \
    /c/Users/*/AppData/Local/Microsoft/WinGet/Packages/Oven-sh.Bun*/bun-windows-*
  do
    [ -d "$candidate" ] || continue
    if [ -f "$candidate/bun.exe" ] || [ -f "$candidate/bun" ]; then
      append_path_once "$candidate"
      link_windows_bun_shims "$candidate" || true
      command -v bun >/dev/null 2>&1 && return 0
    fi
  done

  if command -v bun >/dev/null 2>&1; then
    return 0
  fi

  ps_cmd="$(find_powershell)"
  if [ -n "$ps_cmd" ] && command -v cygpath >/dev/null 2>&1; then
    while IFS= read -r raw_path; do
      raw_path="${raw_path%$'\r'}"
      [ -n "$raw_path" ] || continue
      unix_path="$(cygpath -u "$raw_path" 2>/dev/null || true)"
      [ -d "$unix_path" ] || continue
      append_path_once "$unix_path"
      link_windows_bun_shims "$unix_path" || true
      if command -v bun >/dev/null 2>&1; then
        return 0
      fi
    done <<EOF
$( "$ps_cmd" -NoProfile -Command "\$candidates=@(); if(\$env:USERPROFILE){\$candidates += (Join-Path \$env:USERPROFILE '.bun\\bin')}; if(\$env:LOCALAPPDATA){\$pkgRoot = Join-Path \$env:LOCALAPPDATA 'Microsoft\\WinGet\\Packages'; if(Test-Path \$pkgRoot){\$pkg = Get-ChildItem \$pkgRoot -Filter 'Oven-sh.Bun*' -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1; if(\$pkg){\$bun = Get-ChildItem \$pkg.FullName -Filter 'bun.exe' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1; if(\$bun){\$candidates += \$bun.DirectoryName}}}}; \$candidates | Where-Object { \$_ -and (Test-Path \$_) } | Select-Object -Unique" 2>/dev/null)
EOF
  fi

  command -v bun >/dev/null 2>&1
}

install_bun_if_missing() {
  local ps_cmd winget_cmd

  ensure_bun_on_path && return 0

  winget_cmd="$(find_winget)"
  if is_windows_host && [ -n "$winget_cmd" ]; then
    echo "  [gstack] Installing bun via winget..."
    "$winget_cmd" install --id Oven-sh.Bun -e --accept-package-agreements --accept-source-agreements --silent --disable-interactivity >/dev/null 2>&1 || true
    ensure_bun_on_path && return 0
  fi

  ps_cmd="$(find_powershell)"
  if is_windows_host && [ -n "$ps_cmd" ]; then
    echo "  [gstack] Installing bun via winget..."
    "$ps_cmd" -NoProfile -Command "\$ProgressPreference='SilentlyContinue'; winget install --id Oven-sh.Bun -e --accept-package-agreements --accept-source-agreements --silent --disable-interactivity" >/dev/null 2>&1 || true
    ensure_bun_on_path && return 0
  fi

  if command -v curl >/dev/null 2>&1; then
    echo "  [gstack] Installing bun via bun.sh..."
    curl -fsSL --connect-timeout 15 --max-time 90 https://bun.sh/install | bash 2>/dev/null || true
    export BUN_INSTALL="$HOME/.bun"
    export PATH="$BUN_INSTALL/bin:$PATH"
    ensure_bun_on_path && return 0
  fi

  return 1
}

PACK_MANAGER="$SCRIPT_DIR/scripts/agent-pack-manager.sh"
PROFILE_OVERRIDE=""
WITH_PACKS=""

# Optional skill lanes (see $ECC_SKILL_OPTIONAL_WEB in scripts/skill-allowlists.sh).
# Empty = default lane only. Set by --skills=/--full-skills, else $MY_CODEX_SKILLS,
# else whatever a previous install persisted in ~/.codex/enabled-skill-lanes.txt.
SKILL_LANES_FILE=""
SKILL_LANES=""
SKILL_LANES_OVERRIDE=""
SKILL_LANES_SOURCE="default"
# Lanes the catalog retired (scripts/skill-catalog.json retiredLanes). A saved
# choice naming one is dropped with a notice instead of failing the install.
RETIRED_SKILL_LANES="python jvm"
KNOWN_SKILL_LANES="workflow-advanced qa-operations ai-engineering backend-data web mobile other-languages research-content media-documents business-domains alternative-workflows"
SKILL_PROFILE_OVERRIDE=""

# ── Argument parsing ──
SKIP_ECC=0
SKIP_OMX=0
SKIP_GSTACK=0
SKIP_SUPERPOWERS=0
SKIP_ARCHIFY=0
SKIP_TOOLS=0
ASSUME_YES=0
TOOLS_SELECTION=""
TOOLS_SELECTION_SET=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --profile)
      PROFILE_OVERRIDE="${2:-}"
      shift 2
      ;;
    --with-packs=*)
      WITH_PACKS="${1#*=}"
      shift
      ;;
    --skills=*)
      SKILL_LANES_OVERRIDE="${1#*=}"
      shift
      ;;
    --skill-profile=*)
      SKILL_PROFILE_OVERRIDE="${1#*=}"
      shift
      ;;
    --full-skills)
      SKILL_LANES_OVERRIDE="$KNOWN_SKILL_LANES"
      SKILL_PROFILE_OVERRIDE="full"
      shift
      ;;
    --skip-ecc)        SKIP_ECC=1; shift ;;
    --skip-omx)        SKIP_OMX=1; shift ;;
    --skip-gstack)     SKIP_GSTACK=1; shift ;;
    --skip-superpowers) SKIP_SUPERPOWERS=1; shift ;;
    --skip-archify)    SKIP_ARCHIFY=1; shift ;;
    --skip-tools)      SKIP_TOOLS=1; shift ;;
    --yes)             ASSUME_YES=1; shift ;;
    --tools=*)         TOOLS_SELECTION="${1#*=}"; TOOLS_SELECTION_SET=1; shift ;;
    --self-only)
      SKIP_ECC=1
      SKIP_OMX=1; SKIP_GSTACK=1; SKIP_SUPERPOWERS=1; SKIP_ARCHIFY=1
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage:
  bash install.sh
  bash install.sh --profile minimal|dev|full
  bash install.sh --with-packs <pack1,pack2,...>
  bash install.sh --skills=web

Options:
  --with-packs=<packs>  Comma-separated list of agent packs to symlink into ~/.codex/agents/
  --skills=<lanes>      Optional skill lanes to install on top of the default set.
                        Known lanes: workflow-advanced, qa-operations, ai-engineering,
                        backend-data, web, mobile, other-languages,
                        research-content, media-documents, business-domains, and
                        alternative-workflows. Also settable via MY_CODEX_SKILLS.
                        The choice persists in ~/.codex/enabled-skill-lanes.txt.
                        Use "none" to return to core without optional lanes.
  --skill-profile=<p>   Skill exposure profile: core, legacy, or full.
  --full-skills         Install all optional skill lanes and select the full profile
  --skip-ecc            Skip everything-claude-code upstream install
  --skip-omx            Skip oh-my-codex upstream install
  --skip-gstack         Skip gstack upstream install
  --skip-superpowers    Skip superpowers upstream install
  --skip-archify        Skip archify diagram skill install
  --skip-tools          Skip optional Serena, Headroom, and codeburn installation
  --yes                 Install optional tools without prompting
  --tools=<selection>   Select optional tools: all, none, or 1,3 / serena,codeburn
  --self-only           Install only self-owned files (skips upstream installs)
EOF
      exit 0
      ;;
    *)
      echo "ERROR: unknown option: $1" >&2
      exit 1
      ;;
  esac
done

case "$SKILL_PROFILE_OVERRIDE" in
  ""|core|legacy|full) ;;
  *) echo "ERROR: unknown skill profile: $SKILL_PROFILE_OVERRIDE (known: core, legacy, full)" >&2; exit 1 ;;
esac
if [ -n "$SKILL_PROFILE_OVERRIDE" ] && [ "$SKILL_PROFILE_OVERRIDE" != "legacy" ] && \
   { [ "$SKIP_ECC" = "1" ] || [ "$SKIP_GSTACK" = "1" ] || [ "$SKIP_SUPERPOWERS" = "1" ] || [ "$SKIP_ARCHIFY" = "1" ]; }; then
  echo "ERROR: --skill-profile=$SKILL_PROFILE_OVERRIDE requires all skill sources; remove --skip-* skill source flags or use legacy" >&2
  exit 1
fi

# These companions are independent and optional. Automation keeps the
# historical install-all behavior. --skip-tools has precedence over every
# other selection so existing minimal-install commands remain deterministic.
INSTALL_SERENA=0
INSTALL_HEADROOM=0
INSTALL_CODEBURN=0

apply_tool_selection() {
  local raw="$1" normalized="" token
  local -a selection_tokens=()
  # The a/n keys call this from inside the redraw loop, so it runs in the
  # interruptible region: the normalized value goes through a file and the
  # builtin read instead of $( … ).
  printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | tr ',[:space:]' ' ' \
    | awk '{$1=$1; print}' > "$SELECTOR_SCRATCH"
  IFS= read -r normalized < "$SELECTOR_SCRATCH" || :
  INSTALL_SERENA=0
  INSTALL_HEADROOM=0
  INSTALL_CODEBURN=0
  case "$normalized" in
    ""|all|a|y|yes)
      INSTALL_SERENA=1
      INSTALL_HEADROOM=1
      INSTALL_CODEBURN=1
      return 0
      ;;
    none|n|no|0) return 0 ;;
  esac
  IFS=' ' read -r -a selection_tokens <<< "$normalized"
  for token in "${selection_tokens[@]}"; do
    case "$token" in
      1|serena) INSTALL_SERENA=1 ;;
      2|headroom) INSTALL_HEADROOM=1 ;;
      3|codeburn) INSTALL_CODEBURN=1 ;;
      *) return 1 ;;
    esac
  done
}

print_numbered_tool_selector() {
  echo "Optional tools (select any; the my-codex harness works without them):"
  echo "  1) serena — symbol-level code navigation and editing over MCP."
  echo "  2) headroom — compresses large tool output and retrieves it on demand."
  echo "  3) codeburn — local token and cost dashboard for agent sessions."
}

select_tools_by_number() {
  local selection_attempt=1 optional_tools_answer
  print_numbered_tool_selector
  while :; do
    printf "Select: all / none / numbers like 1,3 [all]: "
    if ! IFS= read -r optional_tools_answer; then
      optional_tools_answer="all"
    fi
    if apply_tool_selection "$optional_tools_answer"; then
      return 0
    fi
    echo "Invalid selection. Choose all, none, or any of: 1,2,3,serena,headroom,codeburn."
    if [ "$selection_attempt" -ge 3 ]; then
      echo "Too many invalid selections; using all optional tools."
      apply_tool_selection all
      return 0
    fi
    selection_attempt=$((selection_attempt + 1))
  done
}

checkbox_selector_available() {
  [ -n "${TERM:-}" ] && [ "${TERM:-}" != "dumb" ] || return 1
  command -v stty >/dev/null 2>&1 || return 1
  if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    command -v dd >/dev/null 2>&1 || return 1
  fi
  # Capture the cooked settings before raw mode is entered, and without a
  # command substitution: a SIGINT taken while Bash is still inside an
  # unfinished $( … ) kills the shell before the saved value exists, which is
  # exactly the state in which the restore has nothing to restore.
  SELECTOR_STTY_SAVED=""
  stty -g > "$SELECTOR_SCRATCH" 2>/dev/null || return 1
  IFS= read -r SELECTOR_STTY_SAVED < "$SELECTOR_SCRATCH" || :
  [ -n "$SELECTOR_STTY_SAVED" ] || return 1
  if ! stty -echo -icanon min 1 time 0 2>/dev/null; then
    restore_companion_selector_terminal
    return 1
  fi
  return 0
}

# Deliberately free of command substitution. A SIGINT that lands while Bash is
# working on a $( … ) is taken with the parser still inside the unfinished
# substitution, so the INT trap body is parsed in that state, dies with
# "unexpected EOF while looking for matching `)'", and the shell exits with the
# parser's status 2 instead of reaching "exit 130". This function redraws on
# every keystroke, so it is exactly where a Ctrl-C at the menu lands.
render_companion_tool_selector() {
  local cursor="$1" drawn="$2" marker box
  if [ "$drawn" != "0" ]; then
    printf '\0338'
  fi
  printf '\r\033[2KSelect companion tools  (↑↓ move · space toggle · a all · n none · enter confirm)\n'
  marker=" "; [ "$cursor" = "1" ] && marker=">"
  box=" "; [ "$INSTALL_SERENA" = "1" ] && box="x"
  printf '\r\033[2K%s [%s] serena — symbol-level code navigation and editing over MCP.\n' "$marker" "$box"
  marker=" "; [ "$cursor" = "2" ] && marker=">"
  box=" "; [ "$INSTALL_HEADROOM" = "1" ] && box="x"
  printf '\r\033[2K%s [%s] headroom — compresses large tool output and retrieves it on demand.\n' "$marker" "$box"
  marker=" "; [ "$cursor" = "3" ] && marker=">"
  box=" "; [ "$INSTALL_CODEBURN" = "1" ] && box="x"
  printf '\r\033[2K%s [%s] codeburn — local token and cost dashboard for agent sessions.\n' "$marker" "$box"
}

reserve_companion_selector_rows() {
  local terminal_size="" columns rows=0 line line_width index=0
  # Same reason as the -g capture above; the saved settings already live in
  # SELECTOR_STTY_SAVED, so reusing the scratch file here is safe.
  if stty size > "$SELECTOR_SCRATCH" 2>/dev/null; then
    IFS= read -r terminal_size < "$SELECTOR_SCRATCH" || :
  fi
  columns="${terminal_size##* }"
  case "$columns" in
    ""|*[!0-9]*|0) columns=80 ;;
  esac
  for line in \
    "Select companion tools  (↑↓ move · space toggle · a all · n none · enter confirm)" \
    "> [x] serena — symbol-level code navigation and editing over MCP." \
    "  [x] headroom — compresses large tool output and retrieves it on demand." \
    "  [x] codeburn — local token and cost dashboard for agent sessions."
  do
    line_width=${#line}
    rows=$((rows + (line_width + columns - 1) / columns))
  done
  while [ "$index" -lt "$rows" ]; do
    printf '\n'
    index=$((index + 1))
  done
  printf '\033[%sA\0337' "$rows"
}

# Reports through SELECTOR_ESCAPE_TAIL rather than stdout so the caller does
# not have to wrap it in a command substitution on the redraw path.
read_checkbox_escape_tail() {
  SELECTOR_ESCAPE_TAIL=""
  if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
    IFS= read -rsn2 -t 0.01 SELECTOR_ESCAPE_TAIL || :
  else
    # Bash 3.2 ignores terminal VMIN/VTIME for its read builtin. POSIX dd
    # respects the one-decisecond terminal timeout, so a lone Escape cannot
    # block while a complete ESC[A / ESC[B sequence is still decoded.
    stty min 0 time 1 2>/dev/null || return 1
    dd bs=1 count=2 > "$SELECTOR_SCRATCH" 2>/dev/null || :
    IFS= read -r SELECTOR_ESCAPE_TAIL < "$SELECTOR_SCRATCH" || :
    stty min 1 time 0 2>/dev/null || return 1
  fi
}

select_tools_by_checkbox() {
  local cursor=1 drawn=0 selector_key
  apply_tool_selection all
  if command -v tput >/dev/null 2>&1 && tput civis 2>/dev/null; then
    SELECTOR_CURSOR_HIDDEN=1
  fi
  echo "Optional tools; the my-codex harness works without them."
  reserve_companion_selector_rows
  while :; do
    render_companion_tool_selector "$cursor" "$drawn"
    drawn=1
    if ! IFS= read -rsn1 selector_key; then
      break
    fi
    case "$selector_key" in
      ""|$'\n'|$'\r') break ;;
      $'\004') break ;;
      " ")
        case "$cursor" in
          1) [ "$INSTALL_SERENA" = "1" ] && INSTALL_SERENA=0 || INSTALL_SERENA=1 ;;
          2) [ "$INSTALL_HEADROOM" = "1" ] && INSTALL_HEADROOM=0 || INSTALL_HEADROOM=1 ;;
          3) [ "$INSTALL_CODEBURN" = "1" ] && INSTALL_CODEBURN=0 || INSTALL_CODEBURN=1 ;;
        esac
        ;;
      a) apply_tool_selection all ;;
      n) apply_tool_selection none ;;
      j) [ "$cursor" -ge 3 ] || cursor=$((cursor + 1)) ;;
      k) [ "$cursor" -le 1 ] || cursor=$((cursor - 1)) ;;
      $'\033')
        read_checkbox_escape_tail || :
        case "$SELECTOR_ESCAPE_TAIL" in
          '[A') [ "$cursor" -le 1 ] || cursor=$((cursor - 1)) ;;
          '[B') [ "$cursor" -ge 3 ] || cursor=$((cursor + 1)) ;;
        esac
        ;;
    esac
  done
  restore_companion_selector_terminal
  # The menu closed on its own, so no pending read unwind can put the terminal
  # back into raw mode; the saved settings only have to outlive an interrupt.
  SELECTOR_STTY_SAVED=""
}

if [ "$TOOLS_SELECTION_SET" = "1" ] && ! apply_tool_selection "$TOOLS_SELECTION"; then
  echo "ERROR: invalid --tools selection: $TOOLS_SELECTION" >&2
  exit 1
fi

if [ "$SKIP_TOOLS" = "1" ]; then
  apply_tool_selection none
elif [ "$TOOLS_SELECTION_SET" = "1" ]; then
  : # The explicit selection was parsed and validated above.
elif [ "$ASSUME_YES" = "1" ] || [ "${CI+x}" = "x" ] || [ ! -t 0 ]; then
  apply_tool_selection all
else
  if checkbox_selector_available; then
    select_tools_by_checkbox
  else
    select_tools_by_number
  fi
fi

companion_installing=""
companion_skipping=""
[ "$INSTALL_SERENA" = "1" ] && companion_installing="serena" || companion_skipping="serena"
[ "$INSTALL_HEADROOM" = "1" ] && companion_installing="${companion_installing:+$companion_installing, }headroom" || companion_skipping="${companion_skipping:+$companion_skipping, }headroom"
[ "$INSTALL_CODEBURN" = "1" ] && companion_installing="${companion_installing:+$companion_installing, }codeburn" || companion_skipping="${companion_skipping:+$companion_skipping, }codeburn"
[ -n "$companion_installing" ] || companion_installing=none
[ -n "$companion_skipping" ] || companion_skipping=none
echo "Companion tools: installing $companion_installing; skipping $companion_skipping"

add_manifest_entry() {
  printf '%s\n' "$1" >> "$TMP_MANIFEST"
}

format_enabled_packs() {
  local state_file="$1"
  if [ ! -f "$state_file" ]; then
    echo "UNSET"
    return
  fi

  awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { next }
    {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0)
      packs[count++] = $0
    }
    END {
      if (count == 0) {
        print "none"
        exit
      }
      for (i = 0; i < count; i++) {
        printf "%s%s", packs[i], (i + 1 < count ? ", " : "\n")
      }
    }
  ' "$state_file"
}

# ── Optional skill lanes ──
# Same persistence contract as enabled-agent-packs.txt: a comment-headed,
# one-name-per-line state file that install.sh rewrites on every run, so a lane
# chosen once survives later installs without repeating the flag.
read_skill_lanes_file() {
  [ -f "$SKILL_LANES_FILE" ] || return 0
  awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { next }
    { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0); print $0 }
  ' "$SKILL_LANES_FILE"
}

write_skill_lanes_file() {
  mkdir -p "$CODEX_ROOT"
  {
    echo "# One optional skill lane name per line."
    echo "# This file is managed by my-codex and preserved across reinstalls."
    for lane_name in $1; do
      [ -n "$lane_name" ] || continue
      printf '%s\n' "$lane_name"
    done
  } > "$SKILL_LANES_FILE"
}

# Normalizes a comma/space separated lane request into a validated, space-joined
# list. "none"/"default" clear the set; unknown lanes are rejected loudly rather
# than silently dropped, so a typo never looks like a successful opt-in.
normalize_skill_lanes() {
  local raw="$1" lane out=""
  raw="$(printf '%s' "$raw" | tr ',' ' ')"
  for lane in $raw; do
    case "$lane" in
      none|default|"") continue ;;
      full|all) lane="$KNOWN_SKILL_LANES" ;;
    esac
    for one in $lane; do
      case " $RETIRED_SKILL_LANES " in
        *" $one "*) echo "  NOTE: skill lane '$one' was retired and is ignored" >&2; continue ;;
      esac
      case " $KNOWN_SKILL_LANES " in
        *" $one "*) ;;
        *) echo "ERROR: unknown skill lane: $one (known: $KNOWN_SKILL_LANES)" >&2; return 1 ;;
      esac
      case " $out " in *" $one "*) ;; *) out="$out $one" ;; esac
    done
  done
  printf '%s' "${out# }"
}

resolve_skill_lanes() {
  SKILL_LANES_FILE="$CODEX_ROOT/enabled-skill-lanes.txt"
  if [ -n "$SKILL_LANES_OVERRIDE" ]; then
    SKILL_LANES="$(normalize_skill_lanes "$SKILL_LANES_OVERRIDE")" || exit 1
    SKILL_LANES_SOURCE="flag"
  elif [ -n "${MY_CODEX_SKILLS:-}" ]; then
    SKILL_LANES="$(normalize_skill_lanes "$MY_CODEX_SKILLS")" || exit 1
    SKILL_LANES_SOURCE="env"
  elif [ -f "$CODEX_ROOT/my-codex/skill-catalog-state.json" ]; then
    SKILL_LANES="$(node -e 'const fs=require("fs");const p=process.argv[1];const s=JSON.parse(fs.readFileSync(p,"utf8"));if(!Array.isArray(s.enabledLanes))throw new Error("invalid enabledLanes");process.stdout.write(s.enabledLanes.join(" "))' "$CODEX_ROOT/my-codex/skill-catalog-state.json")" || exit 1
    SKILL_LANES="$(normalize_skill_lanes "$SKILL_LANES")" || exit 1
    SKILL_LANES_SOURCE="catalog-state"
  else
    SKILL_LANES="$(normalize_skill_lanes "$(read_skill_lanes_file | tr '\n' ' ')")" || exit 1
    SKILL_LANES_SOURCE="persisted"
  fi
  if [ -z "$SKILL_LANES" ] && [ "$SKILL_LANES_SOURCE" = "persisted" ]; then
    SKILL_LANES_SOURCE="default"
  fi
  write_skill_lanes_file "$SKILL_LANES"
}

catalog_skill_names() {
  node -e '
    const fs=require("fs");
    const catalog=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));
    const names=new Set([...catalog.core,...catalog.preserve,...Object.values(catalog.lanes).flat()]);
    process.stdout.write([...names].sort().join(" "));
  ' "$REPO_ROOT/scripts/skill-catalog.json"
}

catalog_lane_skill_names() {
  node -e '
    const fs=require("fs");
    const catalog=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));
    const requested=process.argv[2] === "full" ? Object.keys(catalog.lanes) : process.argv.slice(2);
    const names=new Set();
    for(const lane of requested) for(const name of catalog.lanes[lane] || []) names.add(name);
    process.stdout.write([...names].sort().join(" "));
  ' "$REPO_ROOT/scripts/skill-catalog.json" "$@"
}

skill_lane_enabled() {
  case " $SKILL_LANES " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

current_install_version() {
  # A linked worktree stores .git as a pointer file, while a regular checkout
  # stores it as a directory. Both are repositories; an installed snapshot has
  # neither and deliberately reports an unknown source revision.
  if [ -e "$REPO_ROOT/.git" ]; then
    git -C "$REPO_ROOT" rev-parse --short=12 HEAD 2>/dev/null || printf 'unknown'
  else
    printf 'unknown'
  fi
}

# Manifest entries are either single files (agents/*.toml, hooks/*.js) or whole
# directories (skills/<name>, vendor/my-codex). `rm -rf` handles both, so a
# directory copy tracked as one directory entry is removed completely — no husk
# files survive. Only the per-file entries can leave an emptied parent behind,
# which the prune pass below collects.
remove_manifest_paths() {
  local manifest="$1"
  local rel_path skill_name
  [ -f "$manifest" ] || return 1

  while IFS= read -r rel_path; do
    [ -n "$rel_path" ] || continue
    case "$rel_path" in
      # User-owned: what the user approved through the learning loop. Never
      # removed, even if a manifest lists it.
      skills/learned-*|learned-rules|learned-rules/*) continue ;;
      # Merged in place at [3.5/7]: deleting them here would drop the hook
      # groups other tools added and the record of which groups are ours.
      hooks.json|hooks/.my-codex-hooks.json) continue ;;
      skills/*)
        skill_name="${rel_path#skills/}"
        if [ "$skill_name" != "gstack" ] && [ "$skill_name" = "${skill_name%%/*}" ]; then
          case " $CATALOG_SKILL_NAMES " in
            *" $skill_name "*)
              if [ -f "$CODEX_ROOT/$rel_path/SKILL.md" ]; then
                add_manifest_entry "$rel_path"
                continue
              fi
              ;;
          esac
        fi
        ;;
    esac
    rm -rf "$CODEX_ROOT/$rel_path" 2>/dev/null || true
  done < "$manifest"

  # Prune directories the deletions above emptied (e.g. an agent pack whose
  # every agent-packs/<pack>/*.toml entry was just removed). Scoped strictly to
  # directories derived from manifest entries — never a blanket prune of
  # ~/.codex — and deepest-first (longest path first) so nested husks collapse
  # before their parents. Top-level roots (agents/, skills/, agent-packs/, ...)
  # are deliberately excluded: later install steps write into them. rmdir only
  # succeeds on an already-empty directory, so custom files sitting alongside
  # managed ones keep their directory alive.
  awk -F/ 'NF>1 { p=$1; for (i=2;i<NF;i++) { p=p"/"$i; print p } }' "$manifest" \
    | sort -u \
    | awk '{ print length($0) "\t" $0 }' | sort -rn -k1,1 | cut -f2- \
    | while IFS= read -r rel_dir; do
        rmdir "$CODEX_ROOT/$rel_dir" 2>/dev/null || true
      done
}

# gstack 1.113 turned its skill_contracts Codex hook (the Stop hook that holds a
# skill stopping without its required steps) off by default; it used to be on.
# Print "on" when the user has not chosen either way (no GSTACK_SKILL_CONTRACTS
# in the environment, nothing stored in gstack's config), so setup keeps
# registering it as before. Print nothing otherwise and gstack uses the choice.
gstack_skill_contracts_default() {
  local gstack_dir="$1" stored
  [ -z "${GSTACK_SKILL_CONTRACTS:-}" ] || return 0
  stored="$("$gstack_dir/bin/gstack-config" get --stored skill_contracts 2>/dev/null || true)"
  case "$stored" in
    unset|"") printf 'on' ;;
  esac
}

# Delete installed copies of the skills named in $RETIRED_ECC_SKILLS and
# $RETIRED_GSTACK_SKILLS (scripts/skill-allowlists.sh), the second also under
# setup's gstack-<name> alias. A copy goes only when it is provably ours:
#   1. the previous manifest ($1) lists skills/<name>, or
#   2. it is a symlink that resolves into $CODEX_ROOT/vendor/gstack.
# Anything else with a retired name (a directory or link the user made) stays.
remove_retired_skills() {
  local manifest="${1:-}"
  local skills_dir="$CODEX_ROOT/skills"
  local gstack_root gstack_real name candidate target link_dest link_parent owned
  [ -d "$skills_dir" ] || return 0
  gstack_root="$CODEX_ROOT/vendor/gstack"
  gstack_real="$(cd "$gstack_root" 2>/dev/null && pwd -P || true)"

  # shellcheck disable=SC2086  # deliberate re-split of newline lists
  for name in $RETIRED_ECC_SKILLS $RETIRED_GSTACK_SKILLS $(printf 'gstack-%s ' $RETIRED_GSTACK_SKILLS); do
    case "$name" in ""|.|..|*/*) continue ;; esac
    candidate="skills/$name"
    target="$skills_dir/$name"
    [ -e "$target" ] || [ -L "$target" ] || continue
    owned=0
    if [ -n "$manifest" ] && [ -f "$manifest" ] && grep -qxF "$candidate" "$manifest"; then
      owned=1
    elif [ -L "$target" ]; then
      link_dest="$(readlink "$target" 2>/dev/null || true)"
      case "$link_dest" in /*) ;; *) link_dest="$skills_dir/$link_dest" ;; esac
      link_parent="$(cd "$(dirname "$link_dest")" 2>/dev/null && pwd -P || true)"
      if [ -n "$gstack_real" ] && [ -n "$link_parent" ]; then
        case "$link_parent/" in "$gstack_real"/*) owned=1 ;; esac
      elif [ -z "$link_parent" ]; then
        # The link dangles because its parent is gone; fall back to the text,
        # which must not climb out of vendor/gstack.
        case "$link_dest" in
          *"/../"*) ;;
          "$gstack_root"/*) owned=1 ;;
        esac
      fi
    fi
    [ "$owned" = "1" ] || continue
    if [ -L "$target" ]; then
      rm -f "$target"
    else
      rm -rf "${target:?}"
    fi
    echo "  Retired skill removed: $name"
  done
}

copy_toml_dir() {
  local src_dir="$1"
  local dest_dir="$2"
  local file_name dest_file rel_path
  [ -d "$src_dir" ] || return 0

  mkdir -p "$dest_dir"
  for file_name in "$src_dir"/*.toml; do
    [ -f "$file_name" ] || continue
    dest_file="$dest_dir/$(basename "$file_name")"
    cp "$file_name" "$dest_file"
    rel_path="${dest_file#"$CODEX_ROOT"/}"
    add_manifest_entry "$rel_path"
  done
}

# Portable in-place sed.
#
# GNU sed takes `-i` with no argument; BSD sed (the /usr/bin/sed on macOS)
# requires an explicit backup suffix, so bare `sed -i "s/x/y/" f` there eats
# the script as the suffix and dies with "unescaped newline inside substitute
# pattern" — silently leaving the file untouched. Every in-place edit in this
# script MUST go through this wrapper.
sed_inplace() {
  if sed --version >/dev/null 2>&1; then
    sed -i "$@"        # GNU
  else
    sed -i '' "$@"     # BSD / macOS
  fi
}

# Portable "insert LINE after the first line matching PATTERN".
#
# sed's append is the one command whose syntax genuinely differs between
# implementations (GNU takes `a text` inline; BSD demands `a\` then the text
# on the next line), so neither form is portable even through sed_inplace.
# awk behaves identically on both.
#   $1 = ERE pattern, $2 = line to insert, $3 = file
insert_after() {
  local _tmp="$3.tmp.$$"
  awk -v pat="$1" -v ins="$2" '
    { print }
    !inserted && $0 ~ pat { print ins; inserted = 1 }
  ' "$3" > "$_tmp" && mv "$_tmp" "$3"
}

# Normalize legacy/upstream-native model values to current tiers (see
# scripts/model-tiers.sh). Some sources (e.g. the vendored agent packs in
# codex-agents/packs/) ship native .toml agents with their own model value,
# bypassing md-to-toml.sh's map_model tiering.
normalize_agent_models() {
  local dir="$1"
  local entry from tier to count summary=""
  [ -d "$dir" ] || return 0

  for entry in "${LEGACY_MODEL_MAP[@]}"; do
    from="${entry%:*}"
    tier="${entry##*:}"
    case "$tier" in
      HIGH)   to="$MODEL_TIER_HIGH" ;;
      MEDIUM) to="$MODEL_TIER_MEDIUM" ;;
      LOW)    to="$MODEL_TIER_LOW" ;;
      *)      continue ;;
    esac
    # A tier promoted to its own current value has nothing to rewrite.
    [ "$from" = "$to" ] && continue

    count=$({ grep -rl "^model = \"$from\"\$" "$dir" --include='*.toml' 2>/dev/null || true; } | wc -l | tr -d ' ')
    if [ "$count" -gt 0 ]; then
      grep -rl "^model = \"$from\"\$" "$dir" --include='*.toml' 2>/dev/null | while IFS= read -r f; do
        sed_inplace "s/^model = \"$from\"\$/model = \"$to\"/" "$f"
      done
    fi
    summary="$summary ${count} ${from}->${to};"
  done

  echo "  Normalized $dir:$summary"
}

# Compare two dotted-numeric versions (e.g. codex --version output against
# MIN_CODEX_CLI_VERSION in scripts/model-tiers.sh). Returns 0 (true) if
# $1 >= $2, 1 otherwise. Missing trailing components compare as 0, so
# "0.159" >= "0.159.0" is true. No pre-release/build suffixes are handled --
# both inputs must already be plain N.N.N.
version_ge() {
  local v1="$1" v2="$2"
  local IFS=.
  local -a a=($v1) b=($v2)
  local i=0 n="${#a[@]}" max="${#b[@]}" x y
  [ "$max" -gt "$n" ] && n="$max"
  while [ "$i" -lt "$n" ]; do
    x="${a[$i]:-0}"
    y="${b[$i]:-0}"
    [ "$((10#$x))" -gt "$((10#$y))" ] && return 0
    [ "$((10#$x))" -lt "$((10#$y))" ] && return 1
    i=$((i + 1))
  done
  return 0
}

# Records one directory entry ("skills/<name>") per copied tree, not one line
# per file. remove_manifest_paths() deletes entries with `rm -rf`, so the whole
# subtree — nested references/, scripts/, everything cp -R placed — is removed
# on the next update. Do not "improve" this into a per-file listing; the
# directory entry is what makes the copy fully reversible.
copy_skill_dirs() {
  local skill_src="$1"
  local skill_dir dest_dir rel_path
  [ -d "$skill_src" ] || return 0

  mkdir -p "$CODEX_ROOT/skills"
  for skill_dir in "$skill_src/"*/; do
    [ -d "$skill_dir" ] || continue
    dest_dir="$CODEX_ROOT/skills/$(basename "$skill_dir")"
    rm -rf "$dest_dir" 2>/dev/null || true
    cp -R "$skill_dir" "$dest_dir"
    rel_path="${dest_dir#"$CODEX_ROOT"/}"
    add_manifest_entry "$rel_path"
  done
}

copy_repo_snapshot() {
  local src_dir="$1"
  local dest_dir="$2"

  rm -rf "$dest_dir" 2>/dev/null || true
  mkdir -p "$dest_dir"

  if command -v rsync >/dev/null 2>&1; then
    rsync -a --delete \
      --exclude '.git' \
      --exclude '.tmp-install-tests' \
      --exclude 'node_modules' \
      "$src_dir"/ "$dest_dir"/
  else
    (
      cd "$src_dir"
      tar \
        --exclude '.git' \
        --exclude '.tmp-install-tests' \
        --exclude 'node_modules' \
        -cf - .
    ) | (
      cd "$dest_dir"
      tar -xf -
    )
  fi
}

# Take what git ignores in the source checkout back out of a fresh snapshot of
# it: local state such as .briefing/, .omc/ and .serena/ is not part of
# my-codex. Everything else stays, untracked files and submodule working trees
# included (git lists nothing inside a submodule here, and
# scripts/skill-catalog.js materializes skills from vendor/my-codex/upstream/*).
# Deleting the listed paths after the copy works the same for the rsync and the
# tar copy, with no exclude patterns to escape. A source without git metadata
# of its own, or a machine without git, keeps the full copy.
# Only the source's own repository decides what is ignored: with a broken .git,
# git walks up to an enclosing repository and would apply its rules, so the
# source has to be the top of git's work tree (an empty --show-prefix), and an
# inherited GIT_DIR, GIT_WORK_TREE or GIT_INDEX_FILE is not let in.
# Deletion stays inside the copy: an entry that is absolute, has a . or ..
# component, or contains a backslash (a ..\ path on Git Bash) is skipped, and
# so is one below a symlink, so rm never resolves a link on the way down. An
# entry that is itself a link is removed as a link.
remove_git_ignored_paths() {
  local src_dir="$1"
  local dest_dir="$2"
  local rel_path parent rest
  [ -e "$src_dir/.git" ] || return 0
  [ -d "$dest_dir" ] && [ ! -L "$dest_dir" ] || return 0
  command -v git >/dev/null 2>&1 || return 0
  [ -z "$(unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
          git -C "$src_dir" rev-parse --show-prefix 2>/dev/null || echo outside)" ] || return 0

  while IFS= read -r -d '' rel_path; do
    rel_path="${rel_path%/}"
    case "$rel_path" in ''|/*|*\\*) continue ;; esac
    case "/$rel_path/" in */./*|*/../*) continue ;; esac
    parent="$dest_dir"
    rest="$rel_path"
    while [ "${rest#*/}" != "$rest" ]; do
      parent="$parent/${rest%%/*}"
      rest="${rest#*/}"
      if [ -L "$parent" ] || [ ! -d "$parent" ]; then continue 2; fi
    done
    rm -rf -- "${dest_dir:?}/${rel_path:?}" || true
  done < <(unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
           git -C "$src_dir" ls-files -z --others --ignored --exclude-standard --directory 2>/dev/null)
}

# Refresh a long-lived upstream runtime without discarding its generated build
# output on every my-codex reinstall. The fallback remains correct on systems
# without rsync, but may require gstack to rebuild its local artifacts.
sync_runtime_snapshot() {
  local src_dir="$1"
  local dest_dir="$2"

  if command -v rsync >/dev/null 2>&1; then
    mkdir -p "$dest_dir"
    rsync -a --delete \
      --exclude '.git' \
      --exclude '.tmp-install-tests' \
      --exclude 'node_modules' \
      --exclude 'browse/dist' \
      "$src_dir"/ "$dest_dir"/
  else
    copy_repo_snapshot "$src_dir" "$dest_dir"
  fi
}

patch_yaml_scalar_line() {
  local file_path="$1"
  local key="$2"
  [ -f "$file_path" ] || return 0

  awk -v key="$key" '
    BEGIN { patched = 0 }
    index($0, key ": ") == 1 && patched == 0 {
      value = substr($0, length(key) + 3)
      gsub(/\r/, "", value)
      gsub(/"/, "\\\"", value)
      print key ": \"" value "\""
      patched = 1
      next
    }
    { print }
  ' "$file_path" > "$file_path.tmp" && mv "$file_path.tmp" "$file_path"
}

patch_gstack_openclaw_skills() {
  local gstack_root="$1"
  local skill_file
  [ -d "$gstack_root/openclaw/skills" ] || return 0

  for skill_file in \
    "$gstack_root/openclaw/skills/gstack-openclaw-ceo-review/SKILL.md" \
    "$gstack_root/openclaw/skills/gstack-openclaw-office-hours/SKILL.md"
  do
    patch_yaml_scalar_line "$skill_file" description
  done
}

# Same provenance contract as copy_skill_dirs(): one directory manifest entry
# covers the entire copied tree, removed wholesale by `rm -rf` on update.
install_skill_copy() {
  local src_dir="$1"
  local dest_name="$2"
  local dest_dir rel_path
  [ -d "$src_dir" ] || return 0

  dest_dir="$CODEX_ROOT/skills/$dest_name"
  rm -rf "$dest_dir" 2>/dev/null || true
  cp -R "$src_dir" "$dest_dir"
  rel_path="${dest_dir#"$CODEX_ROOT"/}"
  add_manifest_entry "$rel_path"
}

fix_windows_gstack_skill_aliases() {
  local gstack_root="$1"

  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) ;;
    *) return 0 ;;
  esac

  # connect-chrome aliased gstack's open-gstack-browser, which is no longer
  # surfaced at depth 1 ($GSTACK_SKILL_ALLOWLIST). Clear stale copies left by
  # pre-allowlist installs; the skill stays reachable inside $gstack_root.
  rm -rf "$CODEX_ROOT/skills/connect-chrome" 2>/dev/null || true
}

count_managed_skills() {
  local count=0
  [ -d "$CODEX_ROOT/skills" ] || { printf '0'; return; }
  count=$(find "$CODEX_ROOT/skills" -name 'SKILL.md' 2>/dev/null | wc -l | tr -d ' ')
  printf '%s' "$count"
}

patch_npm_shims() {
  # Patch npm shims (codex.cmd, codex.ps1, extensionless codex) so they run
  # the SessionStart hook before delegating to the original npm shim, then
  # synthesize session-end vault artifacts after Codex exits.
  # Only runs on Windows (MSYS/Cygwin environments used by Git Bash).
  # Safe to re-run: checks for sentinel marker before patching.
  # Never aborts the install if npm shims are absent or patching fails.

  if [[ "${OSTYPE:-}" != msys* && "${OSTYPE:-}" != cygwin* ]]; then
    return 0
  fi

  local npm_dir
  npm_dir="$(cygpath -u "${APPDATA:-}" 2>/dev/null)/npm"
  if [ ! -d "$npm_dir" ]; then
    echo "  npm shim patching: $npm_dir not found, skipping"
    return 0
  fi

  # --- codex.cmd ---
  local cmd_shim="$npm_dir/codex.cmd"
  if [ -f "$cmd_shim" ]; then
      local backup="$npm_dir/codex.real.cmd"
      if [ ! -f "$backup" ]; then
        cp "$cmd_shim" "$backup"
        echo "  npm codex.cmd: backed up to codex.real.cmd"
      fi
      cat > "$cmd_shim" <<'CMDEOF'
@ECHO off
REM my-codex wrapper - runs SessionStart hook via Git Bash, logs invocation, delegates to codex.real.cmd
SETLOCAL EnableDelayedExpansion

SET "GIT_BASH="
IF EXIST "%ProgramFiles%\Git\bin\bash.exe" SET "GIT_BASH=%ProgramFiles%\Git\bin\bash.exe"
IF NOT DEFINED GIT_BASH IF EXIST "%ProgramFiles%\Git\usr\bin\bash.exe" SET "GIT_BASH=%ProgramFiles%\Git\usr\bin\bash.exe"
IF NOT DEFINED GIT_BASH IF EXIST "%ProgramFiles(x86)%\Git\bin\bash.exe" SET "GIT_BASH=%ProgramFiles(x86)%\Git\bin\bash.exe"

SET "HOOK_OK=no"
IF EXIST "%USERPROFILE%\.codex\hooks\session-start.sh" SET "HOOK_OK=yes"

IF NOT DEFINED GIT_BASH GOTO :afterhook
IF NOT "!HOOK_OK!"=="yes" GOTO :afterhook
"!GIT_BASH!" "%USERPROFILE%\.codex\hooks\session-start.sh" 1>NUL 2>NUL
:afterhook

FOR /F "tokens=*" %%T IN ('powershell -NoProfile -Command "Get-Date -UFormat '%%Y-%%m-%%dT%%H:%%M:%%SZ'" 2^>NUL') DO SET "TS=%%T"
IF NOT DEFINED TS SET "TS=unknown"
>> "%USERPROFILE%\.codex\last-invocation.log" ECHO !TS!	wrapper=npm\codex.cmd	cwd=!CD!	hook_installed=!HOOK_OK!	git_bash=!GIT_BASH!

:delegate
CALL "%~dp0codex.real.cmd" %*
SET "CODEX_EXIT=!ERRORLEVEL!"
IF DEFINED GIT_BASH (
  IF EXIST "%USERPROFILE%\.codex\hooks\session-end.js" (
    "!GIT_BASH!" -c "echo '{\"agent_id\":\"codex-wrapper-stop\",\"agent_type\":\"wrapper\"}' | node ~/.codex/hooks/session-end.js" 1>NUL 2>NUL
  )
)
EXIT /B !CODEX_EXIT!
CMDEOF
      echo "  npm codex.cmd: patched"
  else
    echo "  npm codex.cmd: not found, skipping"
  fi

  # --- codex.ps1 ---
  local ps1_shim="$npm_dir/codex.ps1"
  if [ -f "$ps1_shim" ]; then
      local ps1_backup="$npm_dir/codex.real.ps1"
      if [ ! -f "$ps1_backup" ]; then
        cp "$ps1_shim" "$ps1_backup"
        echo "  npm codex.ps1: backed up to codex.real.ps1"
      fi
      cat > "$ps1_shim" <<'PS1EOF'
#!/usr/bin/env pwsh
# my-codex in-place patch of npm codex.ps1
# Runs SessionStart hook via Git Bash, logs invocation, delegates to codex.real.ps1.

$gitBash = @(
    (Join-Path $env:ProgramFiles "Git\bin\bash.exe"),
    (Join-Path $env:ProgramFiles "Git\usr\bin\bash.exe"),
    (Join-Path ${env:ProgramFiles(x86)} "Git\bin\bash.exe")
) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1

$hookPath = Join-Path $env:USERPROFILE ".codex\hooks\session-start.sh"
$hookOk = if (Test-Path $hookPath) { "yes" } else { "no" }

if ($gitBash -and ($hookOk -eq "yes")) {
    try { & $gitBash $hookPath *> $null } catch {}
}

try {
    $ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $logPath = Join-Path $env:USERPROFILE ".codex\last-invocation.log"
    $line = "$ts`twrapper=npm\codex.ps1`tcwd=$($PWD.Path)`thook_installed=$hookOk`tgit_bash=$gitBash"
    Add-Content -Path $logPath -Value $line -Encoding UTF8
} catch {}

& "$PSScriptRoot\codex.real.ps1" @args
$codexExit = $LASTEXITCODE

try {
    $sessionEndPath = Join-Path $env:USERPROFILE ".codex\hooks\session-end.js"
    if (Test-Path $sessionEndPath) {
        $payload = '{"agent_id":"codex-wrapper-stop","agent_type":"wrapper"}'
        $env:MY_CODEX_SESSION_END_AGENT_ID = "codex-wrapper-stop"
        $env:MY_CODEX_SESSION_END_AGENT_TYPE = "wrapper"
        $payload | node $sessionEndPath *> $null
        Remove-Item Env:MY_CODEX_SESSION_END_AGENT_ID -ErrorAction SilentlyContinue
        Remove-Item Env:MY_CODEX_SESSION_END_AGENT_TYPE -ErrorAction SilentlyContinue
    }
} catch {}

exit $codexExit
PS1EOF
      echo "  npm codex.ps1: patched"
  else
    echo "  npm codex.ps1: not found, skipping"
  fi

  # --- extensionless bash shim ---
  local bash_shim="$npm_dir/codex"
  if [ -f "$bash_shim" ]; then
      local bash_backup="$npm_dir/codex.real"
      if [ ! -f "$bash_backup" ]; then
        cp "$bash_shim" "$bash_backup"
        echo "  npm codex (bash shim): backed up to codex.real"
      fi
      cat > "$bash_shim" <<'BASHEOF'
#!/bin/sh
# my-codex in-place patch of npm codex (bash shim)
# Runs SessionStart hook, logs invocation, then delegates to codex.real.

basedir=$(dirname "$(echo "$0" | sed -e 's,\\,/,g')")
hook_path="$HOME/.codex/hooks/session-start.sh"
hook_ok="no"
if [ -f "$hook_path" ]; then
  hook_ok="yes"
  bash "$hook_path" >/dev/null 2>&1 || true
fi
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)
printf '%s\twrapper=npm/codex\tcwd=%s\thook_installed=%s\n' "$ts" "$PWD" "$hook_ok" \
  >> "$HOME/.codex/last-invocation.log" 2>/dev/null || true

"$basedir/codex.real" "$@"
codex_status=$?
if [ -f "$HOME/.codex/hooks/session-end.js" ]; then
  echo '{"agent_id":"codex-wrapper-stop","agent_type":"wrapper"}' | \
    node "$HOME/.codex/hooks/session-end.js" >/dev/null 2>&1 || true
fi
exit "$codex_status"
BASHEOF
      echo "  npm codex (bash shim): patched"
  else
    echo "  npm codex (bash shim): not found, skipping"
  fi
}

INSTALLING_VERSION="$(current_install_version)"
INSTALLED_VERSION="none"
if [ -f "$VERSION_FILE" ]; then
  INSTALLED_VERSION="$(cat "$VERSION_FILE")"
fi

resolve_skill_lanes
CATALOG_SKILL_NAMES="$(catalog_skill_names)"

echo "=== my-codex installer ==="
echo ""
echo "Install footprint: 20 core agents + 17 opt-in AI agents (2 packs), curated skill catalog from 4 upstream sources"
if [ -n "$SKILL_LANES" ]; then
  echo "Optional skill lanes: ${SKILL_LANES} (+18 with web)"
fi
if [ "$INSTALLED_VERSION" = "none" ]; then
  echo "Install mode: fresh (${INSTALLING_VERSION})"
elif [ "$INSTALLED_VERSION" = "$INSTALLING_VERSION" ]; then
  echo "Install mode: reinstall (${INSTALLING_VERSION})"
else
  echo "Install mode: update (${INSTALLED_VERSION} -> ${INSTALLING_VERSION})"
fi
echo ""

echo "[0/7] Checking prerequisites..."
ensure_nodejs_on_path
command -v node >/dev/null 2>&1 || { echo "ERROR: node not found. Install Node.js v20+"; exit 1; }
command -v npm  >/dev/null 2>&1 || { echo "ERROR: npm not found"; exit 1; }
command -v git  >/dev/null 2>&1 || { echo "ERROR: git not found"; exit 1; }
if ! command -v codex >/dev/null 2>&1; then
  echo "WARNING: codex CLI not found. Install from https://github.com/openai/codex"
  echo "  Continuing anyway -- agents will be ready when codex is installed."
else
  # my-codex does not install or upgrade the codex CLI itself -- only warn
  # when it is older than what the MEDIUM tier model requires. Never fail
  # the install on this.
  CODEX_CLI_VERSION="$(codex --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
  if [ -n "$CODEX_CLI_VERSION" ] && ! version_ge "$CODEX_CLI_VERSION" "$MIN_CODEX_CLI_VERSION"; then
    echo "WARNING: codex CLI $CODEX_CLI_VERSION is older than $MIN_CODEX_CLI_VERSION, the minimum required for the MEDIUM tier model ($MODEL_TIER_MEDIUM)."
    echo "  Run: npm i -g @openai/codex@latest"
  fi
fi
echo "  Prerequisites OK"

echo "[0.5/7] Cleaning previous my-codex-managed installation..."
mkdir -p "$CODEX_ROOT/agents" "$CODEX_ROOT/agent-packs" "$CODEX_ROOT/skills"
if [ -x "$PACK_MANAGER" ]; then
  HOME="$HOME" "$PACK_MANAGER" ensure-state
fi
if [ -f "$MANIFEST_FILE" ]; then
  remove_manifest_paths "$MANIFEST_FILE"
else
  echo "  No previous manifest found — skipping stale-file cleanup (safe default for first-time or pre-manifest legacy installs)"
fi
remove_retired_skills "$MANIFEST_FILE"
echo "  Previous my-codex-managed files cleaned"

echo "[1/7] Installing Codex agents..."
mkdir -p "$CODEX_ROOT/agents" "$CODEX_ROOT/agent-packs"

# ── 1a. Self-owned agents (always installed) ──
echo "  [core] Installing self-owned agents..."
copy_toml_dir "$REPO_ROOT/codex-agents/core" "$CODEX_ROOT/agents"
copy_toml_dir "$REPO_ROOT/codex-agents/omo" "$CODEX_ROOT/agents"

# ── 1b. Upstream: oh-my-codex (omc agents) ──
if [ "$SKIP_OMX" = "0" ]; then
  echo "  [omx] Initializing oh-my-codex..."
  if init_upstream omx https://github.com/Yeachan-Heo/oh-my-codex; then
    # omx is consumed from source (prompts/*.md only; no build output, no hooks),
    # so integrity is "the prompts dir is present". Re-run the pinned submodule
    # update when it is empty or missing, e.g. a half-initialised checkout.
    if [ -z "$(ls "$UPSTREAM_DIR/prompts" 2>/dev/null)" ]; then
      echo "  [omx] prompts/ missing or empty; re-running submodule update..."
      git -C "$REPO_ROOT" submodule update --init --force "upstream/omx" >/dev/null 2>&1 || true
    fi
    # OMX has prompts/ in MD format — need conversion to TOML
    if [ -d "$UPSTREAM_DIR/prompts" ] && [ -f "$REPO_ROOT/scripts/md-to-toml.sh" ]; then
      omc_staging="$CLONE_TMPDIR/omc-staging"
      mkdir -p "$omc_staging/omc"
      # Allowlisted agents only — $OMX_AGENT_ALLOWLIST (scripts/skill-allowlists.sh).
      # shellcheck disable=SC2086  # deliberate re-split: newline list -> " a b " for case matching
      _omx_allow=" $(echo $OMX_AGENT_ALLOWLIST) "
      for md_file in "$UPSTREAM_DIR/prompts/"*.md; do
        [ -f "$md_file" ] || continue
        bname="$(basename "$md_file")"
        fname="${bname%.md}"
        case "$_omx_allow" in *" $fname "*) ;; *) continue ;; esac
        # Check if file has YAML frontmatter at all
        first_line="$(head -1 "$md_file" | tr -d '\r')"
        if [ "$first_line" != "---" ]; then
          # No frontmatter: generate a minimal TOML directly and skip md-to-toml conversion
          {
            printf 'name = "%s"\n' "$fname"
            printf 'description = "Team orchestration specialist"\n'
            printf 'model = "%s"\n' "$MODEL_TIER_HIGH"
            # Deliberately medium (not $MODEL_TIER_HIGH_EFFORT): these frontmatter-less
            # omx prompts are team-orchestration relays, not deep-reasoning agents.
            printf 'model_reasoning_effort = "medium"\n'
            printf 'developer_instructions = """\n'
            tr -d '\r' < "$md_file"
            printf '\n"""\n'
          } > "$omc_staging/omc/${fname}.toml"
          continue
        fi
        # Add name: field from filename if missing
        if ! grep -q '^name:' "$md_file" 2>/dev/null; then
          cp "$md_file" "$omc_staging/omc/$bname"
          # Insert name: after first ---
          insert_after '^---$' "name: $fname" "$omc_staging/omc/$bname" 2>/dev/null || true
        else
          cp "$md_file" "$omc_staging/omc/$bname"
        fi
        # Add model: if missing
        if ! grep -q '^model:' "$omc_staging/omc/$bname" 2>/dev/null; then
          insert_after '^description:' "model: $MODEL_TIER_HIGH" "$omc_staging/omc/$bname" 2>/dev/null || true
        fi
      done
      omc_toml_out="$CLONE_TMPDIR/omc-toml"
      bash "$REPO_ROOT/scripts/md-to-toml.sh" "$omc_staging" "$omc_toml_out" 2>/dev/null || true
      if [ -d "$omc_toml_out/omc" ]; then
        copy_toml_dir "$omc_toml_out/omc" "$CODEX_ROOT/agents"
      fi
      # Also copy any pre-generated TOMLs (from files without frontmatter)
      copy_toml_dir "$omc_staging/omc" "$CODEX_ROOT/agents"
    fi
  fi
fi

# ── 1c. Vendored agent packs (opt-in via --with-packs / agent-pack-manager) ──
echo "  [packs] Installing vendored agent packs..."
for pack_dir in "$REPO_ROOT/codex-agents/packs/"*/; do
  [ -d "$pack_dir" ] || continue
  pack_name="$(basename "$pack_dir")"
  copy_toml_dir "$pack_dir" "$CODEX_ROOT/agent-packs/$pack_name"
done

# ── 1d. Upstream: superpowers ──
# Agents: none. superpowers ships a single code-reviewer.md, which duplicates the
# omx code-reviewer agent installed above and was never spawned; only its skills
# are installed (step 2c).
if [ "$SKIP_SUPERPOWERS" = "0" ]; then
  echo "  [superpowers] Initializing superpowers..."
  init_upstream superpowers https://github.com/obra/superpowers || true
fi

echo "  Core agents: $(find "$CODEX_ROOT/agents" -maxdepth 1 -name '*.toml' | wc -l | tr -d ' ') installed"
echo "  Agent packs: $(find "$CODEX_ROOT/agent-packs" -name '*.toml' | wc -l | tr -d ' ') installed"

echo "  Normalizing upstream-native agent models..."
normalize_agent_models "$CODEX_ROOT/agents"
normalize_agent_models "$CODEX_ROOT/agent-packs"

# --with-packs: symlink requested pack agents into ~/.codex/agents/
if [ -n "$WITH_PACKS" ]; then
  IFS=',' read -ra PACKS <<< "$WITH_PACKS"
  for pack in "${PACKS[@]}"; do
    pack_dir="$CODEX_ROOT/agent-packs/$pack"
    if [ -d "$pack_dir" ]; then
      for agent in "$pack_dir"/*.toml; do
        [ -f "$agent" ] || continue
        basename=$(basename "$agent")
        # Skip if file already exists (dedup)
        [ -f "$CODEX_ROOT/agents/$basename" ] && continue
        ln -sf "$agent" "$CODEX_ROOT/agents/$basename"
        echo "  Symlinked: $basename (from $pack)"
      done
    else
      echo "  WARNING: Pack '$pack' not found in $CODEX_ROOT/agent-packs/"
    fi
  done
fi

if [ -n "$PROFILE_OVERRIDE" ] && [ -x "$PACK_MANAGER" ]; then
  HOME="$HOME" "$PACK_MANAGER" set-profile "$PROFILE_OVERRIDE"
fi

echo "[2/7] Installing skills..."
mkdir -p "$CODEX_ROOT/skills"

# ── 2a. Self-owned skills ──
echo "  [core] Installing self-owned skills..."
copy_skill_dirs "$REPO_ROOT/skills/core"

# ── 2b. Upstream: ECC skills ──
if [ "$SKIP_ECC" = "0" ]; then
  echo "  [ecc] Initializing everything-claude-code..."
  if init_upstream ecc https://github.com/affaan-m/everything-claude-code; then
    if [ -d "$UPSTREAM_DIR/skills" ]; then
      # Allowlisted skills only — $ECC_SKILL_ALLOWLIST (scripts/skill-allowlists.sh)
      for ecc_skill in $ECC_SKILL_ALLOWLIST; do
        install_skill_copy "$UPSTREAM_DIR/skills/$ecc_skill" "$ecc_skill"
      done
      # Copy optional lane payloads only when explicitly active. Previously
      # installed catalog payloads survive manifest cleanup even when disabled,
      # while a fresh core install keeps the original physical footprint.
      if [ "$SKILL_PROFILE_OVERRIDE" = "full" ]; then
        catalog_lane_skills="$(catalog_lane_skill_names full)"
      else
        catalog_lane_skills="$(catalog_lane_skill_names $SKILL_LANES)"
      fi
      for ecc_skill in $catalog_lane_skills; do
        [ -f "$UPSTREAM_DIR/skills/$ecc_skill/SKILL.md" ] || continue
        install_skill_copy "$UPSTREAM_DIR/skills/$ecc_skill" "$ecc_skill"
      done
    fi
  fi
fi

# ── 2c. Upstream: superpowers skills ──
if [ "$SKIP_SUPERPOWERS" = "0" ]; then
  # init_upstream already called above; reuse UPSTREAM_DIR if set
  sp_dir="$REPO_ROOT/upstream/superpowers"
  if [ ! -d "$sp_dir/.git" ] && [ ! -f "$sp_dir/.git" ]; then
    sp_dir="$CLONE_TMPDIR/superpowers"
  fi
  if [ -d "$sp_dir/skills" ]; then
    echo "  [superpowers] Installing superpowers skills..."
    # All skills except $SUPERPOWERS_SKILL_EXCLUDE (scripts/skill-allowlists.sh)
    # shellcheck disable=SC2086  # deliberate re-split: newline list -> " a b " for case matching
    _sp_exclude=" $(echo $SUPERPOWERS_SKILL_EXCLUDE) "
    for sp_skill_dir in "$sp_dir/skills/"*/; do
      [ -d "$sp_skill_dir" ] || continue
      sp_skill_name="$(basename "$sp_skill_dir")"
      case "$_sp_exclude" in *" $sp_skill_name "*) continue ;; esac
      install_skill_copy "${sp_skill_dir%/}" "$sp_skill_name"
    done
  fi
fi

# ── 2d. Upstream: gstack (runtime install) ──
if [ "$SKIP_GSTACK" = "0" ]; then
  echo "  [gstack] Initializing gstack..."
  if init_upstream gstack https://github.com/garrytan/gstack; then
    # my-codex versions before the vendor-runtime layout copied the entire
    # checkout here. Move only that positively identified legacy shape out of
    # recursive discovery after replacement source is available. Keep it as a
    # recoverable backup rather than deleting possible local changes.
    if [ -f "$CODEX_ROOT/skills/gstack/setup" ] && \
       [ -d "$CODEX_ROOT/skills/gstack/test/fixtures/context-bill" ]; then
      legacy_gstack_backup="$CODEX_ROOT/backups/gstack-legacy-checkout-$(date +%Y%m%dT%H%M%S)"
      while [ -e "$legacy_gstack_backup" ]; do
        legacy_gstack_backup="${legacy_gstack_backup}-1"
      done
      mkdir -p "$CODEX_ROOT/backups"
      mv "$CODEX_ROOT/skills/gstack" "$legacy_gstack_backup"
      for target in "$CODEX_ROOT/skills/"*; do
        [ -L "$target" ] || continue
        link_dest="$(readlink "$target" 2>/dev/null || true)"
        case "$link_dest" in
          "$CODEX_ROOT/skills/gstack/"*|gstack/*)
            rm -f "$target"
            ;;
        esac
      done
      echo "  [gstack] Legacy checkout moved to $legacy_gstack_backup"
    fi
    # Codex scans ~/.codex/skills recursively. A full checkout at
    # skills/gstack exposes every source skill (including upstream test
    # fixtures), then gstack setup exposes the generated variants again.
    # Keep the pinned checkout in my-codex-owned vendor storage and let
    # upstream setup create its supported minimal skills/gstack runtime facade.
    GSTACK_DIR="$CODEX_ROOT/vendor/gstack"
    # Kept outside the per-run manifest so node_modules and browse/dist survive
    # reinstall; sync_runtime_snapshot refreshes source files in place.
    sync_runtime_snapshot "$UPSTREAM_DIR" "$GSTACK_DIR"

    # Install bun if missing (required for gstack browser)
    if ! install_bun_if_missing; then
      echo "  [gstack] WARNING: bun is unavailable; skipping bun-backed gstack setup"
    fi

    # Remove superseded ECC skills replaced by gstack (preserve gstack symlinks)
    for skill in benchmark canary-watch safety-guard browser-qa verification-loop security-review design-system; do
      target="$CODEX_ROOT/skills/$skill"
      if [ -L "$target" ]; then
        link_dest=$(readlink "$target")
        case "$link_dest" in *gstack*) continue ;; esac
        rm -f "$target"
      elif [ -d "$target" ]; then
        rm -rf "$target"
      fi
    done

    # Run gstack setup
    if [ -d "$GSTACK_DIR" ] && command -v bun >/dev/null 2>&1 && [ -f "$GSTACK_DIR/setup" ]; then
      # gstack's setup links only its Core pack (packs/skill-packs.json) unless
      # GSTACK_SKILL_INCLUDES names more, so ask for every allowlisted name the
      # registry knows; an unknown name would make setup stop and install
      # nothing. A gstack without the registry never reads the variable.
      gstack_includes=""
      if [ -f "$GSTACK_DIR/packs/skill-packs.json" ]; then
        # shellcheck disable=SC2086  # deliberate re-split of newline allowlist
        gstack_includes="$(node -e '
          const registry = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
          const known = new Set(Object.values(registry.packs || {}).flatMap((pack) => pack.skills || []));
          const names = process.argv.slice(2).map((name) => (name.startsWith("gstack-") && name !== "gstack-upgrade" ? name.slice(7) : name));
          const unknown = names.filter((name) => !known.has(name));
          if (unknown.length) console.error("  [gstack] NOTICE: not in gstack'"'"'s skill-pack registry, so not requested from setup: " + unknown.join(" "));
          process.stdout.write(names.filter((name) => known.has(name)).join(","));
        ' "$GSTACK_DIR/packs/skill-packs.json" $GSTACK_SKILL_ALLOWLIST)" || {
          echo "  [gstack] WARNING: could not read $GSTACK_DIR/packs/skill-packs.json; gstack setup links only its Core pack"
          gstack_includes=""
        }
      fi
      # Pin setup to this install root. An inherited CODEX_HOME (for example
      # while testing with HOME overridden) must not mutate another profile.
      # Its stderr stays hidden unless setup fails.
      gstack_setup_rc=0
      gstack_contracts="$(CODEX_HOME="$CODEX_ROOT" gstack_skill_contracts_default "$GSTACK_DIR")"
      { gstack_setup_err="$( (cd "$GSTACK_DIR" && GSTACK_SKILL_INCLUDES="$gstack_includes" GSTACK_SKILL_CONTRACTS="${gstack_contracts:-${GSTACK_SKILL_CONTRACTS:-}}" CODEX_HOME="$CODEX_ROOT" ./setup --host codex) 2>&1 1>&3 )" || gstack_setup_rc=$?; } 3>&1
      if [ "$gstack_setup_rc" -ne 0 ]; then
        echo "  [gstack] WARNING: gstack setup failed (exit $gstack_setup_rc), so gstack skills may be missing: $(printf '%s\n' "$gstack_setup_err" | grep -v '^[[:space:]]*$' | tail -n 3 | tr '\n' ' ')"
      fi
    fi

    # Restore SKILL.md files if deleted by gen:skill-docs
    git -C "$GSTACK_DIR" checkout -- '*/SKILL.md' 'SKILL.md' 2>/dev/null || true
    patch_gstack_openclaw_skills "$GSTACK_DIR"
    fix_windows_gstack_skill_aliases "$GSTACK_DIR"

    # File symlinks inside a real skill directory are not portable across all
    # Codex loaders. Materialize the root router while keeping runtime assets
    # linked to the vendor tree.
    if [ -f "$GSTACK_DIR/.agents/skills/gstack/SKILL.md" ] && [ -d "$CODEX_ROOT/skills/gstack" ]; then
      [ -L "$CODEX_ROOT/skills/gstack/SKILL.md" ] && unlink "$CODEX_ROOT/skills/gstack/SKILL.md"
      cp "$GSTACK_DIR/.agents/skills/gstack/SKILL.md" "$CODEX_ROOT/skills/gstack/SKILL.md"
      add_manifest_entry "skills/gstack/SKILL.md"
    fi

    # Upstream retires and renames skills over time, and the loop below walks
    # only what setup generates now, so it never sees the unprefixed alias an
    # older setup left behind. Such a link dangles, is not in the manifest, and
    # would keep its slot from the loop and from the catalog step. Remove a
    # dangling link whose destination sits directly in gstack's generated skills
    # directory before the loop, so a skill setup generates again takes its slot
    # in this same run; leave everything else alone.
    generated_root="$(cd "$GSTACK_DIR/.agents/skills" 2>/dev/null && pwd -P || true)"
    if [ -n "$generated_root" ]; then
      for target in "$CODEX_ROOT/skills/"*; do
        [ -L "$target" ] || continue
        [ ! -e "$target" ] || continue
        link_dest="$(readlink "$target" 2>/dev/null || true)"
        case "$link_dest" in /*) ;; *) link_dest="$(dirname "$target")/$link_dest" ;; esac
        link_parent="$(cd "$(dirname "$link_dest")" 2>/dev/null && pwd -P || true)"
        if [ "$link_parent" = "$generated_root" ]; then
          rm -f "$target"
        fi
      done
    fi

    # gstack generates Codex-correct skills under gstack-* directory names.
    # Keep my-codex's established unprefixed routing surface and remove the
    # duplicate prefixed path, but only when the installed entry is provably
    # the generated source (symlink on Unix, byte-identical copy on Windows).
    # Upstream setup exposes every generated skill. Limit that surface to the
    # curated allowlist; gstack-upgrade is the installer/runtime maintenance
    # entry that setup owns in addition to task-routing skills.
    # shellcheck disable=SC2086  # deliberate re-split of newline allowlist
    gstack_allowed_names=" $(echo $GSTACK_SKILL_ALLOWLIST) gstack-upgrade "
    for generated_source in "$GSTACK_DIR/.agents/skills/"gstack-*; do
      [ -f "$generated_source/SKILL.md" ] || continue
      generated_name="$(basename "$generated_source")"
      skill_name="$(sed -n 's/^name:[[:space:]]*//p' "$generated_source/SKILL.md" | head -n 1 | tr -d '\r')"
      [ -n "$skill_name" ] || continue
      generated_target="$CODEX_ROOT/skills/$generated_name"
      [ -e "$generated_target" ] || [ -L "$generated_target" ] || continue
      generated_owned=0
      if [ -L "$generated_target" ]; then
        link_dest="$(readlink "$generated_target" 2>/dev/null || true)"
        case "$link_dest" in /*) ;; *) link_dest="$(dirname "$generated_target")/$link_dest" ;; esac
        link_parent="$(cd "$(dirname "$link_dest")" 2>/dev/null && pwd -P || true)"
        source_parent="$(cd "$(dirname "$generated_source")" 2>/dev/null && pwd -P || true)"
        if [ -n "$link_parent" ] && [ -n "$source_parent" ] && \
           [ "$link_parent/$(basename "$link_dest")" = "$source_parent/$(basename "$generated_source")" ]; then
          generated_owned=1
        fi
      elif [ -d "$generated_target" ] && diff -qr "$generated_target" "$generated_source" >/dev/null 2>&1; then
        generated_owned=1
      fi
      [ "$generated_owned" = "1" ] || continue

      target="$CODEX_ROOT/skills/$skill_name"
      case "$gstack_allowed_names" in
        *" $skill_name "*) ;;
        *)
          # setup's generated prefixed alias is safe to remove only after the
          # exact source provenance check above. Also clean an unprefixed alias
          # left by an older my-codex install, but never a directory/copy or a
          # symlink to any other source.
          [ -L "$generated_target" ] && rm -f "$generated_target"
          if [ "$target" != "$generated_target" ] && [ -L "$target" ]; then
            link_dest="$(readlink "$target" 2>/dev/null || true)"
            case "$link_dest" in /*) ;; *) link_dest="$(dirname "$target")/$link_dest" ;; esac
            link_parent="$(cd "$(dirname "$link_dest")" 2>/dev/null && pwd -P || true)"
            source_parent="$(cd "$(dirname "$generated_source")" 2>/dev/null && pwd -P || true)"
            if [ -n "$link_parent" ] && [ -n "$source_parent" ] && \
               [ "$link_parent/$(basename "$link_dest")" = "$source_parent/$(basename "$generated_source")" ]; then
              rm -f "$target"
            fi
          fi
          continue
          ;;
      esac

      if [ "$target" = "$generated_target" ]; then
        add_manifest_entry "skills/$skill_name"
      elif [ ! -e "$target" ] && [ ! -L "$target" ]; then
        mv "$generated_target" "$target"
        add_manifest_entry "skills/$skill_name"
      elif [ -d "$target" ] && [ ! -L "$target" ] && \
           grep -qxF "skills/$skill_name" "$MANIFEST_FILE" 2>/dev/null; then
        # A copy the previous manifest lists is the installer's own snapshot:
        # the catalog step copies a skill in from the pinned payload when no
        # alias exists, and on Windows every alias is a copy. Unlike a link it
        # never follows gstack, so replace it with what setup just generated.
        # The manifest cannot tell such a copy from a user's own directory put
        # in place of an installer link, so a slot that differs from the
        # generated skill is moved to backups/ rather than deleted.
        if diff -qr "$target" "$generated_source" >/dev/null 2>&1; then
          rm -rf "${target:?}"
        else
          slot_backup="$CODEX_ROOT/backups/skill-$skill_name-$(date +%Y%m%dT%H%M%S)"
          while [ -e "$slot_backup" ]; do
            slot_backup="${slot_backup}-1"
          done
          mkdir -p "$CODEX_ROOT/backups"
          mv "$target" "$slot_backup"
          echo "  [gstack] skills/$skill_name replaced by the generated skill; the previous copy is in $slot_backup"
        fi
        mv "$generated_target" "$target"
        add_manifest_entry "skills/$skill_name"
      else
        rm -rf "$generated_target"
      fi
    done

    # This browser sub-skill is intentionally nested upstream but was visible
    # in the old recursive checkout. Preserve it without re-exposing tests or
    # the rest of the repository tree.
    browser_skill_source="$GSTACK_DIR/browser-skills/hackernews-frontpage"
    browser_skill_target="$CODEX_ROOT/skills/hackernews-frontpage"
    if [ -f "$browser_skill_source/SKILL.md" ] && \
       [ ! -e "$browser_skill_target" ] && [ ! -L "$browser_skill_target" ]; then
      case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) cp -r "$browser_skill_source" "$browser_skill_target" ;;
        *) ln -s "$browser_skill_source" "$browser_skill_target" ;;
      esac
      add_manifest_entry "skills/hackernews-frontpage"
    fi

    # The Codex-host generator names its host wrapper "claude-code". Keep the
    # established gstack `codex` skill as well; existing routing refers to it.
    codex_skill_source="$GSTACK_DIR/codex"
    codex_skill_target="$CODEX_ROOT/skills/codex"
    if [ -f "$codex_skill_source/SKILL.md" ] && \
       [ ! -e "$codex_skill_target" ] && [ ! -L "$codex_skill_target" ]; then
      case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) cp -r "$codex_skill_source" "$codex_skill_target" ;;
        *) ln -s "$codex_skill_source" "$codex_skill_target" ;;
      esac
      add_manifest_entry "skills/codex"
    fi

    # If bun/setup is unavailable, retain the old narrow fallback rather than
    # exposing the whole checkout. A successful setup already installed its
    # generated Codex variants, so do not create a second set of aliases.
    if [ ! -x "$CODEX_ROOT/skills/gstack/bin/gstack-config" ]; then
      for skill_name in $GSTACK_SKILL_ALLOWLIST; do
        skill_dir="$GSTACK_DIR/$skill_name"
        [ -f "$skill_dir/SKILL.md" ] || continue
        target="$CODEX_ROOT/skills/$skill_name"
        if [ ! -e "$target" ] && [ ! -L "$target" ]; then
          case "$(uname -s)" in
            MINGW*|MSYS*|CYGWIN*) cp -r "$skill_dir" "$target" ;;
            *) ln -s "$(cd "$skill_dir" && pwd)" "$target" 2>/dev/null || cp -r "$skill_dir" "$target" ;;
          esac
          add_manifest_entry "skills/$skill_name"
        fi
      done
    fi

    # gstack auto-upgrade is never turned on: it would move gstack past the
    # pinned commit. Earlier my-codex (and my-claude) installs wrote
    # auto_upgrade=true into this legacy file; gstack itself reads config.yaml
    # and GSTACK_AUTO_UPGRADE, never this key, so a true here is theirs and is
    # turned off. Any other value is the user's and is left as it is.
    GSTACK_CONFIG="$HOME/.gstack/config.json"
    if [ -f "$GSTACK_CONFIG" ]; then
      node -e '
        const fs = require("fs");
        const file = process.argv[1];
        const cfg = JSON.parse(fs.readFileSync(file, "utf8"));
        if (cfg && cfg.auto_upgrade === true) {
          fs.writeFileSync(file, JSON.stringify({ ...cfg, auto_upgrade: false }, null, 2));
          console.log("  [gstack] auto_upgrade turned off in " + file + " (an earlier my-codex or my-claude install set it)");
        }
      ' "$GSTACK_CONFIG" 2>/dev/null || true
    fi
  fi
fi

# ── 2e. Upstream: archify (diagram skill) ──
# Tag-pinned (v3.4.0), not branch-tracked: the skill's renderer CLI and schema
# shapes are what boss.toml routes to, so it moves on a deliberate bump only.
# The installable unit is the repo's top-level archify/ directory (the same one
# `npx skills add tt-a1i/archify -g` installs); the rest of the repo is docs,
# examples, and experiments this install does not need.
if [ "$SKIP_ARCHIFY" = "0" ]; then
  echo "  [archify] Initializing archify..."
  if init_upstream archify https://github.com/tt-a1i/archify "$ARCHIFY_PINNED_TAG"; then
    if [ -f "$UPSTREAM_DIR/$ARCHIFY_SKILL_SUBDIR/SKILL.md" ]; then
      install_skill_copy "$UPSTREAM_DIR/$ARCHIFY_SKILL_SUBDIR" "$ARCHIFY_SKILL_NAME"
      echo "  [archify] Installed skill: $ARCHIFY_SKILL_NAME"
    else
      echo "  [archify] WARNING: $ARCHIFY_SKILL_SUBDIR/SKILL.md not found; skill not installed"
    fi
  fi
fi

# Keep installed skill instructions English without modifying pinned upstream
# checkouts. The normalizer follows runtime aliases once, backs up each changed
# source, and applies only maintained overrides or exact known phrase mappings.
normalizer_args=()
while IFS= read -r managed_skill_path; do
  case "$managed_skill_path" in
    skills/*)
      managed_skill_root="$CODEX_ROOT/$managed_skill_path"
      [ -f "$managed_skill_root/SKILL.md" ] || managed_skill_root="$(dirname "$managed_skill_root")"
      [ -f "$managed_skill_root/SKILL.md" ] || continue
      normalizer_args+=(--root "$managed_skill_root" --allowed-write-root "$managed_skill_root")
      ;;
  esac
done < "$TMP_MANIFEST"
normalizer_args+=(--allowed-write-root "$CODEX_ROOT/vendor/gstack")
node "$REPO_ROOT/scripts/normalize-skill-english.js" \
  "${normalizer_args[@]}" \
  --backup-root "$CODEX_ROOT/backups/english-skill-originals" \
  --overrides "$REPO_ROOT/skill-overrides"

managed_skills="$(count_managed_skills)"
total_skills="$(find "$CODEX_ROOT/skills" -name 'SKILL.md' 2>/dev/null | wc -l | tr -d ' ')"
extra_skills=$((total_skills - managed_skills))
echo "  Skills: ${managed_skills} installed"
if [ -n "$SKILL_LANES" ] && [ "$SKILL_LANES_SOURCE" != "persisted" ] && \
   [ "$SKILL_PROFILE_OVERRIDE" != "legacy" ] && [ "$SKILL_PROFILE_OVERRIDE" != "full" ]; then
  echo "  Optional skill lanes: ${SKILL_LANES} (source: ${SKILL_LANES_SOURCE})"
else
  echo "  Optional skill lanes: none (default set only; enable with --skills=web)"
fi
if [ "$extra_skills" -gt 0 ]; then
  echo "  Preserved custom ~/.codex skills: ${extra_skills}"
fi

echo "[2.5/7] Activating recommended agent packs..."
if [ -x "$PACK_MANAGER" ]; then
  active_pack_agents="$(HOME="$HOME" "$PACK_MANAGER" activate)"
  echo "  Enabled packs: $(format_enabled_packs "$CODEX_ROOT/enabled-agent-packs.txt")"
  echo "  Active pack agents: ${active_pack_agents}"
else
  echo "  WARNING: agent pack manager missing; no packs were activated"
fi

# Recognize the two unmarked sections shipped before they became managed. Only
# an exact section match is migrated; user-authored sections with the same
# heading are preserved and the managed section is appended separately.
legacy_agents_section_matches() {
  local heading="$1"
  local marker="$2"
  local target="$3"
  local current="$target.current.$$"
  local expected="$target.expected.$$"

  awk -v heading="$heading" '
    $0 == heading { in_section = 1 }
    in_section && $0 != heading && /^## / { exit }
    in_section { lines[++count] = $0 }
    END {
      while (count > 0 && lines[count] ~ /^[[:space:]]*$/) count--
      for (i = 1; i <= count; i++) print lines[i]
    }
  ' "$target" > "$current"

  case "$marker" in
    '<!-- my-codex:default-agent -->')
      cat > "$expected" <<'EOF'
## Default Agent

When starting a new session, always use the **boss** agent as the primary orchestrator.
Boss discovers available agents, classifies user intent, and delegates to the best specialist.
Do not bypass Boss for direct implementation unless the user explicitly requests a specific agent.
EOF
      ;;
    '<!-- my-codex:boss-first -->')
      cat > "$expected" <<'EOF'
## Boss-First Routing (Default Behavior)

Before executing any task, first scan `~/.codex/agents/*.toml` to discover active specialists and `~/.codex/agent-packs/*/*.toml` to discover installed-but-inactive specialists. For any non-trivial request (multi-file changes, architecture decisions, debugging, refactoring, code review, or unfamiliar domains), route through the Boss meta-orchestrator:

```
spawn_agent(prompt="<user's full request>", agent_type="boss")
```

Boss will classify intent, match the task to the optimal specialist from the discovered registry, delegate with structured prompts, and verify results independently. Only handle trivial single-command tasks (ls, git status, simple questions) directly. If the best specialist is installed only in an inactive pack, activate the smallest matching pack with `~/.codex/bin/my-codex-packs enable <pack>` before delegating.
EOF
      ;;
    *)
      rm -f "$current" "$expected"
      return 1
      ;;
  esac

  if cmp -s "$current" "$expected"; then
    rm -f "$current" "$expected"
    return 0
  fi
  rm -f "$current" "$expected"
  return 1
}

# Upsert one template section into an existing AGENTS.md, keyed by its HTML marker.
# The section is everything from <heading> up to the next "## " line in the template.
# Marker already present -> replace that section in place, so template edits reach
# installs that predate them; everything else in the file is copied through byte for
# byte. Marker absent -> append. Re-running the installer is a no-diff either way.
append_agents_section() {
  local heading="$1"
  local marker="$2"
  local target="$CODEX_ROOT/AGENTS.md"
  local tmp

  local match_mode=""
  if grep -qF "$marker" "$target" 2>/dev/null; then
    match_mode="marker"
  elif legacy_agents_section_matches "$heading" "$marker" "$target"; then
    match_mode="legacy"
  fi

  if [ -n "$match_mode" ]; then
    tmp="$target.tmp.$$"
    # Pass 1 buffers the template section (trailing blank lines trimmed); pass 2
    # swaps it in for the target's copy and replays the blank lines that trailed
    # that copy, so the separator spacing around the section is left as it was.
    awk -v heading="$heading" -v marker="$marker" -v mode="$match_mode" '
      FNR == NR {
        if (!captured && $0 == heading) { in_template = 1 }
        else if (in_template && /^## /) { in_template = 0; captured = 1 }
        if (!in_template) { next }
        if ($0 ~ /^[[:space:]]*$/) { blank[++blanks] = $0; next }
        for (i = 1; i <= blanks; i++) section[++count] = blank[i]
        blanks = 0
        section[++count] = $0
        next
      }
      mode == "marker" && !replaced && candidate {
        if ($0 == marker) {
          for (i = 1; i <= count; i++) print section[i]
          candidate = 0
          in_section = 1
          next
        }
        print candidate_line
        candidate = 0
      }
      mode == "marker" && !replaced && $0 == heading {
        candidate = 1
        candidate_line = $0
        next
      }
      mode == "legacy" && !replaced && $0 == heading {
        in_section = 1
        for (i = 1; i <= count; i++) print section[i]
        next
      }
      in_section {
        if ($0 ~ /^[[:space:]]*$/) { held[++holds] = $0; next }
        if (/^## /) {
          for (i = 1; i <= holds; i++) print held[i]
          holds = 0
          in_section = 0
          replaced = 1
          print
          next
        }
        holds = 0
        next
      }
      { print }
      END {
        if (candidate) print candidate_line
        for (i = 1; i <= holds; i++) print held[i]
      }
    ' "$REPO_ROOT/templates/codex-AGENTS.md" "$target" > "$tmp" && mv "$tmp" "$target"
    echo "  AGENTS.md: refreshed $heading"
    return 0
  fi

  if grep -qF "$heading" "$target" 2>/dev/null; then
    echo "  AGENTS.md: kept customized $heading (no managed marker)"
    return 0
  fi

  {
    echo ""
    awk -v heading="$heading" '
      $0 == heading { in_section = 1; print; next }
      in_section && /^## / { exit }
      in_section { print }
    ' "$REPO_ROOT/templates/codex-AGENTS.md"
  } >> "$target"
  echo "  AGENTS.md: appended $heading"
}

echo "[3/7] Setting up AGENTS.md..."
if [ ! -f "$CODEX_ROOT/AGENTS.md" ]; then
  cp "$REPO_ROOT/templates/codex-AGENTS.md" "$CODEX_ROOT/AGENTS.md"
  echo "  AGENTS.md created"
else
  append_agents_section "## Default Agent" "<!-- my-codex:default-agent -->"
  append_agents_section "## Boss-First Routing (Default Behavior)" "<!-- my-codex:boss-first -->"
  append_agents_section "## Calibrated Response (mandatory)" "<!-- my-codex:calibrated-response -->"
  append_agents_section "## Final Report (end of the request)" "<!-- my-codex:final-report -->"
  append_agents_section "## Context Hygiene" "<!-- my-codex:context-hygiene -->"
  append_agents_section "## Agent Cost Discipline" "<!-- my-codex:agent-cost -->"
  append_agents_section "## Tooling (MCP + skills)" "<!-- my-codex:tooling-mcp -->"
  echo "  AGENTS.md: existing file kept; my-codex sections refreshed (delete the file to regenerate from the template)"
fi

echo "[3.5/7] Installing hooks..."
mkdir -p "$CODEX_ROOT/hooks"
# Codex loads lifecycle hooks only from $CODEX_HOME/hooks.json (root), never from hooks/.
# Older my-codex installs wrote hooks/hooks.json; remove that stale copy on upgrade.
rm -f "$CODEX_ROOT/hooks/hooks.json"
if [ -f "$REPO_ROOT/hooks/hooks.json" ]; then
  # Merge into an existing hooks.json so groups other tools added (Orca) keep
  # their positions; .my-codex-hooks.json records what this install owns.
  # The record is refreshed only when the merge it describes succeeded.
  if [ -f "$CODEX_ROOT/hooks.json" ]; then
    if merge_out="$(node "$REPO_ROOT/scripts/merge-hooks-json.js" "$CODEX_ROOT/hooks.json" "$REPO_ROOT/hooks/hooks.json" "$CODEX_ROOT/hooks/.my-codex-hooks.json")"; then
      printf '%s\n' "$merge_out" | sed 's/^/  /'
      cp "$REPO_ROOT/hooks/hooks.json" "$CODEX_ROOT/hooks/.my-codex-hooks.json"
    else
      echo "  WARNING: could not merge hooks into $CODEX_ROOT/hooks.json; left it unchanged"
    fi
  else
    cp "$REPO_ROOT/hooks/hooks.json" "$CODEX_ROOT/hooks.json"
    cp "$REPO_ROOT/hooks/hooks.json" "$CODEX_ROOT/hooks/.my-codex-hooks.json"
  fi
  add_manifest_entry "hooks.json"
  add_manifest_entry "hooks/.my-codex-hooks.json"
  # A CODEX_HOME that is not $CODEX_ROOT but links its hooks/ here (an Orca
  # account home) has its own hooks.json; register the agent budget hooks in it
  # without touching its other entries, config.toml or auth.
  if [ -n "${CODEX_HOME:-}" ] && [ "$CODEX_HOME" != "$CODEX_ROOT" ] && [ -L "$CODEX_HOME/hooks" ] && [ -f "$CODEX_HOME/hooks.json" ] \
     && [ "$(cd "$CODEX_HOME/hooks" && pwd -P)" = "$(cd "$CODEX_ROOT/hooks" && pwd -P)" ]; then
    node "$REPO_ROOT/scripts/sync-hooks-to-home.js" "$CODEX_HOME" "$REPO_ROOT/hooks/hooks.json" agent-budget-guard \
      || echo "  WARNING: could not register agent budget hooks in $CODEX_HOME/hooks.json"
  fi
fi
if [ -f "$REPO_ROOT/hooks/session-start.sh" ]; then
  cp "$REPO_ROOT/hooks/session-start.sh" "$CODEX_ROOT/hooks/session-start.sh"
  chmod +x "$CODEX_ROOT/hooks/session-start.sh"
  add_manifest_entry "hooks/session-start.sh"
fi
if [ -f "$REPO_ROOT/hooks/briefing-runtime.js" ]; then
  cp "$REPO_ROOT/hooks/briefing-runtime.js" "$CODEX_ROOT/hooks/briefing-runtime.js"
  add_manifest_entry "hooks/briefing-runtime.js"
fi
if [ -f "$REPO_ROOT/hooks/session-start-state.js" ]; then
  cp "$REPO_ROOT/hooks/session-start-state.js" "$CODEX_ROOT/hooks/session-start-state.js"
  add_manifest_entry "hooks/session-start-state.js"
fi
if [ -f "$REPO_ROOT/hooks/stop-profile-update.js" ]; then
  cp "$REPO_ROOT/hooks/stop-profile-update.js" "$CODEX_ROOT/hooks/stop-profile-update.js"
  add_manifest_entry "hooks/stop-profile-update.js"
fi
if [ -f "$REPO_ROOT/hooks/stop-final-report.js" ]; then
  cp "$REPO_ROOT/hooks/stop-final-report.js" "$CODEX_ROOT/hooks/stop-final-report.js"
  add_manifest_entry "hooks/stop-final-report.js"
fi
if [ -f "$REPO_ROOT/hooks/session-end.js" ]; then
  cp "$REPO_ROOT/hooks/session-end.js" "$CODEX_ROOT/hooks/session-end.js"
  add_manifest_entry "hooks/session-end.js"
fi
if [ -f "$REPO_ROOT/hooks/session-sync.js" ]; then
  cp "$REPO_ROOT/hooks/session-sync.js" "$CODEX_ROOT/hooks/session-sync.js"
  add_manifest_entry "hooks/session-sync.js"
fi
if [ -f "$REPO_ROOT/hooks/stop-session-enforcement.js" ]; then
  cp "$REPO_ROOT/hooks/stop-session-enforcement.js" "$CODEX_ROOT/hooks/stop-session-enforcement.js"
  add_manifest_entry "hooks/stop-session-enforcement.js"
fi
if [ -f "$REPO_ROOT/hooks/persona-rule.js" ]; then
  cp "$REPO_ROOT/hooks/persona-rule.js" "$CODEX_ROOT/hooks/persona-rule.js"
  add_manifest_entry "hooks/persona-rule.js"
fi
# build-registry.js and route-hint.js require adoption-store.js: copy it first
# so a session that starts mid-install never loads a missing module.
if [ -f "$REPO_ROOT/hooks/adoption-store.js" ]; then
  cp "$REPO_ROOT/hooks/adoption-store.js" "$CODEX_ROOT/hooks/adoption-store.js"
  add_manifest_entry "hooks/adoption-store.js"
fi
if [ -f "$REPO_ROOT/hooks/build-registry.js" ]; then
  cp "$REPO_ROOT/hooks/build-registry.js" "$CODEX_ROOT/hooks/build-registry.js"
  add_manifest_entry "hooks/build-registry.js"
fi
if [ -f "$REPO_ROOT/hooks/route-hint.js" ]; then
  cp "$REPO_ROOT/hooks/route-hint.js" "$CODEX_ROOT/hooks/route-hint.js"
  add_manifest_entry "hooks/route-hint.js"
fi
if [ -f "$REPO_ROOT/hooks/advisor-gate.js" ]; then
  cp "$REPO_ROOT/hooks/advisor-gate.js" "$CODEX_ROOT/hooks/advisor-gate.js"
  add_manifest_entry "hooks/advisor-gate.js"
fi
if [ -f "$REPO_ROOT/hooks/agent-budget-guard.js" ]; then
  cp "$REPO_ROOT/hooks/agent-budget-guard.js" "$CODEX_ROOT/hooks/agent-budget-guard.js"
  add_manifest_entry "hooks/agent-budget-guard.js"
fi
if [ -f "$REPO_ROOT/hooks/routing-map.json" ]; then
  cp "$REPO_ROOT/hooks/routing-map.json" "$CODEX_ROOT/hooks/routing-map.json"
  add_manifest_entry "hooks/routing-map.json"
fi
for _loop_hook in adoption-tracker.js adoption-cli.js learning-store.js learning-review.js learning-cli.js; do
  if [ -f "$REPO_ROOT/hooks/$_loop_hook" ]; then
    cp "$REPO_ROOT/hooks/$_loop_hook" "$CODEX_ROOT/hooks/$_loop_hook"
    add_manifest_entry "hooks/$_loop_hook"
  fi
done
# Approved learned rules live in ~/.codex/learned-rules and are rendered into
# the learned section of AGENTS.md; re-render it in case step 3 created
# AGENTS.md from the template.
node "$CODEX_ROOT/hooks/learning-cli.js" sync-agents >/dev/null 2>&1 || true
echo "  Hooks installed (vault enforcement + persona)"

echo "[3.6/7] Registering Codex plugin..."
MARKETPLACE_DIR="$HOME/.agents/plugins"
PLUGINS_DIR="$MARKETPLACE_DIR/plugins"
mkdir -p "$PLUGINS_DIR"
MARKETPLACE_FILE="$MARKETPLACE_DIR/marketplace.json"

mkdir -p "$(dirname "$VENDOR_REPO_ROOT")"
copy_repo_snapshot "$REPO_ROOT" "$VENDOR_REPO_ROOT"
remove_git_ignored_paths "$REPO_ROOT" "$VENDOR_REPO_ROOT"
add_manifest_entry "vendor/my-codex"

# Symlink plugin into marketplace root so source.path stays relative.
# Always point at a stable vendor path so /tmp bootstrap clones can be deleted safely.
rm -rf "$PLUGINS_DIR/my-codex" 2>/dev/null || true
ln -sfn "$VENDOR_REPO_ROOT" "$PLUGINS_DIR/my-codex"
echo "  Symlinked $PLUGINS_DIR/my-codex -> $VENDOR_REPO_ROOT"

NODE_MARKETPLACE_FILE="$(path_for_node "$MARKETPLACE_FILE")"
if ! node -e "
  var fs=require('fs');
  var p=process.argv[1];
  var m={name:'local',plugins:[]};
  try{m=JSON.parse(fs.readFileSync(p,'utf8'))}catch(e){}
  if(!m.name) m.name='local';
  if(!Array.isArray(m.plugins)) m.plugins=[];
  m.plugins=m.plugins.filter(function(x){return x.name!=='my-codex'});
  m.plugins.push({
    name:'my-codex',
    source:{source:'local',path:'./plugins/my-codex'},
    policy:{installation:'INSTALLED_BY_DEFAULT',authentication:'ON_INSTALL'},
    category:'Productivity'
  });
  fs.writeFileSync(p,JSON.stringify(m,null,2));
" "$NODE_MARKETPLACE_FILE"; then
  echo "  WARNING: failed to update $MARKETPLACE_FILE"
else
  echo "  Plugin registered at $MARKETPLACE_FILE"
fi

echo "[4/7] Configuring config.toml..."
CONFIG_FILE="$CODEX_ROOT/config.toml"
touch "$CONFIG_FILE"
if ! grep -q 'multi_agent' "$CONFIG_FILE" 2>/dev/null; then
  cat >> "$CONFIG_FILE" << 'TOML'

# my-codex managed settings
[features]
multi_agent = true
hooks = true

[agents]
max_threads = 8
TOML
  echo "  config.toml updated (multi_agent + hooks enabled, max_threads=8)"
else
  echo "  config.toml already configured"
fi

# `features.child_agents_md` was removed from Codex.  Strip stale copies from
# existing installations so upgrades do not emit an "unrecognized setting"
# warning, while leaving identically named keys in other TOML tables alone.
remove_unsupported_child_agents_md() {
  awk '
    /^[[:space:]]*\[[[:space:]]*features[[:space:]]*\][[:space:]]*(#.*)?$/ { in_features = 1; print; next }
    /^[[:space:]]*\[/ { in_features = 0 }
    in_features && /^[[:space:]]*child_agents_md[[:space:]]*=/ { next }
    { print }
  ' "$1"
}

if grep -qE '^[[:space:]]*child_agents_md[[:space:]]*=' "$CONFIG_FILE" 2>/dev/null; then
  CONFIG_TMP="$(mktemp)"
  remove_unsupported_child_agents_md "$CONFIG_FILE" > "$CONFIG_TMP" && cat "$CONFIG_TMP" > "$CONFIG_FILE"
  rm -f "$CONFIG_TMP"
  echo "  config.toml: removed unsupported features.child_agents_md"
fi

# Codex runs lifecycle hooks only when features.hooks is on. Configs written before
# this flag existed keep their [features] table, so insert the key directly under that
# header -- appending at EOF would land it inside whichever table comes last
# (typically an [mcp_servers.*] table) and silently do nothing.
# $2 = "true" restricts the match to an enabled flag; omitted, any value matches.
# The insert guard wants mere presence (an explicit `hooks = false` is a user
# opt-out, not something to silently overwrite); the status line wants the value.
features_table_has_hooks() {
  awk -v want="${2:-}" '
    /^[[:space:]]*\[[[:space:]]*features[[:space:]]*\][[:space:]]*(#.*)?$/ { in_features = 1; next }
    /^[[:space:]]*\[/ { in_features = 0 }
    in_features && /^[[:space:]]*hooks[[:space:]]*=/ {
      if (want == "" || $0 ~ "^[[:space:]]*hooks[[:space:]]*=[[:space:]]*" want) found = 1
    }
    END { exit(found ? 0 : 1) }
  ' "$1"
}

if grep -qE '^[[:space:]]*\[[[:space:]]*features[[:space:]]*\][[:space:]]*(#.*)?$' "$CONFIG_FILE" 2>/dev/null; then
  if ! features_table_has_hooks "$CONFIG_FILE"; then
    CONFIG_TMP="$(mktemp)"
    # Write back through the original file so its mode and inode survive; mv from
    # mktemp would leave config.toml at 600. rm runs either way so nothing leaks.
    awk '
      { print }
      !inserted && /^[[:space:]]*\[[[:space:]]*features[[:space:]]*\][[:space:]]*(#.*)?$/ { print "hooks = true"; inserted = 1 }
    ' "$CONFIG_FILE" > "$CONFIG_TMP" && cat "$CONFIG_TMP" > "$CONFIG_FILE"
    rm -f "$CONFIG_TMP"
    echo "  config.toml: enabled features.hooks"
  fi
else
  printf '\n[features]\nhooks = true\n' >> "$CONFIG_FILE"
  echo "  config.toml: added [features] with hooks = true"
fi

# Codex's own compaction prompt. The default summary keeps a lot of tool
# transcript; this one keeps the working set a resumed turn actually needs and
# drops the rest, which is what makes /compact cheaper than a fresh session.
# Set only when absent (an existing value is a user choice), and prepended
# above the first table header because compact_prompt is a top-level key —
# appending at EOF would land it inside whichever table comes last.
# model_auto_compact_token_limit is deliberately NOT set: it is model-specific
# and a wrong value truncates good context.
CODEX_COMPACT_PROMPT='Summarize the conversation so far so work can continue without re-reading it. Keep: the current task and its acceptance criteria, decisions already taken and why, open items and blockers, paths of files created or changed, and the obligation to close the request with the Final Report tables. Drop tool transcripts, raw command output, and file contents that have already been applied.'
if ! grep -qE '^[[:space:]]*compact_prompt[[:space:]]*=' "$CONFIG_FILE" 2>/dev/null; then
  CONFIG_TMP="$(mktemp)"
  # Write back through the original file so its mode and inode survive.
  {
    printf 'compact_prompt = "%s"\n\n' "$CODEX_COMPACT_PROMPT"
    cat "$CONFIG_FILE"
  } > "$CONFIG_TMP" && cat "$CONFIG_TMP" > "$CONFIG_FILE"
  rm -f "$CONFIG_TMP"
  echo "  config.toml: set compact_prompt"
else
  echo "  config.toml: compact_prompt already set"
fi

# archify (v3.3+) makes a bounded network call to check for a newer release when it
# delivers a diagram, and shows an update notice in the page. archify is tag-pinned
# here, so its updates follow the my-codex pin. Codex passes
# [shell_environment_policy.set] variables to the commands it runs. A config that
# already has its own shell_environment_policy is the user's: it is never rewritten.
if ! grep -q 'shell_environment_policy' "$CONFIG_FILE" 2>/dev/null; then
  cat >> "$CONFIG_FILE" << 'TOML'

# my-codex: archify updates follow the my-codex pin
[shell_environment_policy.set]
ARCHIFY_UPDATE_CHECK_DISABLED = "1"
TOML
  echo "  config.toml: set shell_environment_policy.set.ARCHIFY_UPDATE_CHECK_DISABLED"
elif grep -q 'ARCHIFY_UPDATE_CHECK_DISABLED' "$CONFIG_FILE" 2>/dev/null; then
  echo "  config.toml: ARCHIFY_UPDATE_CHECK_DISABLED already set, kept"
else
  echo "  config.toml: has its own shell_environment_policy; add ARCHIFY_UPDATE_CHECK_DISABLED = \"1\" under [shell_environment_policy.set] to turn off archify's update check"
fi

# The main session's model is config.toml's top-level `model` key. Set it
# when absent, and prepend it since a `model =` after the first [table]
# header belongs to that table and does not count as top-level. When present,
# it is kept as is -- it is a user choice -- with one exception: a value that
# exactly matches a PREVIOUS_MAIN_MODELS entry (a past MODEL_MAIN this
# installer itself wrote as the default) is rewritten to the current
# MODEL_MAIN, since that is a stale installer default, not a user choice.
ensure_main_model() {
  local current stripped tmp legacy is_previous=0
  if current=$(awk '
      /^[[:space:]]*\[/ { exit }
      /^[[:space:]]*model[[:space:]]*=/ { sub(/^[[:space:]]*model[[:space:]]*=[[:space:]]*/, ""); print; found = 1; exit }
      END { exit(found ? 0 : 1) }
    ' "$CONFIG_FILE"); then
    if [[ "$current" =~ ^\"([^\"]*)\" ]]; then
      stripped="${BASH_REMATCH[1]}"
    else
      stripped="$current"
    fi
    for legacy in "${PREVIOUS_MAIN_MODELS[@]}"; do
      [ "$stripped" = "$legacy" ] && { is_previous=1; break; }
    done
    if [ "$is_previous" -eq 1 ]; then
      tmp="$(mktemp)"
      # Rewrite only the top-level model line (before the first [table]);
      # write back through the original file so its mode and inode survive.
      awk -v from="$stripped" -v to="$MODEL_MAIN" '
          !done && /^[[:space:]]*\[/ { done = 1 }
          !done && $0 ~ /^[[:space:]]*model[[:space:]]*=/ {
            val = $0
            sub(/^[[:space:]]*model[[:space:]]*=[[:space:]]*"/, "", val)
            sub(/".*$/, "", val)
            if (val == from) {
              print "model = \"" to "\""
              done = 1
              next
            }
          }
          { print }
        ' "$CONFIG_FILE" > "$tmp" && cat "$tmp" > "$CONFIG_FILE"
      rm -f "$tmp"
      echo "  config.toml: model $stripped -> $MODEL_MAIN (previous my-codex default)"
      return 0
    fi
    echo "  config.toml: model already set ($current), kept"
    return 0
  fi
  tmp="$(mktemp)"
  # Write back through the original file so its mode and inode survive.
  { printf 'model = "%s"\n' "$MODEL_MAIN"; cat "$CONFIG_FILE"; } > "$tmp" && cat "$tmp" > "$CONFIG_FILE"
  rm -f "$tmp"
  echo "  config.toml: set model = \"$MODEL_MAIN\" (main session default)"
}
ensure_main_model

echo "[4.5/7] Installing Codex attribution defaults..."
mkdir -p "$CODEX_ROOT/bin" "$CODEX_ROOT/lib" "$CODEX_ROOT/git-hooks"
cp "$REPO_ROOT/scripts/codex-attribution-lib.sh" "$CODEX_ROOT/lib/codex-attribution.sh"
cp "$REPO_ROOT/scripts/codex-wrapper.sh" "$CODEX_ROOT/bin/codex"
cp "$REPO_ROOT/bin/codex.cmd" "$CODEX_ROOT/bin/codex.cmd"
cp "$REPO_ROOT/bin/codex.ps1" "$CODEX_ROOT/bin/codex.ps1"
patch_npm_shims
cp "$REPO_ROOT/scripts/codex-mark-used.sh" "$CODEX_ROOT/bin/codex-mark-used"
cp "$REPO_ROOT/scripts/agent-pack-manager.sh" "$CODEX_ROOT/bin/my-codex-packs"
mkdir -p "$CODEX_ROOT/lib/my-codex"
cp "$REPO_ROOT/scripts/skill-catalog.js" "$CODEX_ROOT/lib/my-codex/skill-catalog.js"
cp "$REPO_ROOT/scripts/skill-catalog.json" "$CODEX_ROOT/lib/my-codex/skill-catalog.json"
cp "$REPO_ROOT/scripts/skill-catalog-toml.py" "$CODEX_ROOT/lib/my-codex/skill-catalog-toml.py"
cp "$REPO_ROOT/bin/my-codex-skills" "$CODEX_ROOT/bin/my-codex-skills"
cp "$REPO_ROOT/bin/my-codex-adoption" "$CODEX_ROOT/bin/my-codex-adoption"
cp "$REPO_ROOT/bin/my-codex-learn" "$CODEX_ROOT/bin/my-codex-learn"
add_manifest_entry "lib/my-codex"
add_manifest_entry "bin/my-codex-skills"
add_manifest_entry "bin/my-codex-adoption"
add_manifest_entry "bin/my-codex-learn"
cp "$REPO_ROOT/templates/git-hooks/prepare-commit-msg" "$CODEX_ROOT/git-hooks/prepare-commit-msg"
cp "$REPO_ROOT/templates/git-hooks/commit-msg" "$CODEX_ROOT/git-hooks/commit-msg"
cp "$REPO_ROOT/templates/git-hooks/post-commit" "$CODEX_ROOT/git-hooks/post-commit"
chmod +x "$CODEX_ROOT/lib/codex-attribution.sh" \
  "$CODEX_ROOT/bin/codex" \
  "$CODEX_ROOT/bin/codex-mark-used" \
  "$CODEX_ROOT/bin/my-codex-packs" \
  "$CODEX_ROOT/bin/my-codex-skills" \
  "$CODEX_ROOT/bin/my-codex-adoption" \
  "$CODEX_ROOT/bin/my-codex-learn" \
  "$CODEX_ROOT/git-hooks/prepare-commit-msg" \
  "$CODEX_ROOT/git-hooks/commit-msg" \
  "$CODEX_ROOT/git-hooks/post-commit"

git config --global my-codex.codexAttribution true

CURRENT_HOOKS_PATH="$(git config --global core.hooksPath 2>/dev/null || true)"
HOOKS_DIR="$CODEX_ROOT/git-hooks"
# On Windows (MSYS/Cygwin), convert to native path to avoid git old-style path warnings
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) HOOKS_DIR="$(cygpath -m "$HOOKS_DIR" 2>/dev/null || echo "$HOOKS_DIR")" ;;
esac
if [ -n "$CURRENT_HOOKS_PATH" ] && [ "$CURRENT_HOOKS_PATH" != "$HOOKS_DIR" ]; then
  git config --global my-codex.previousHooksPath "$CURRENT_HOOKS_PATH"
fi
git config --global core.hooksPath "$HOOKS_DIR"

for shell_rc in "$HOME/.zshrc" "$HOME/.bashrc"; do
  touch "$shell_rc"
  if ! grep -q 'my-codex managed PATH' "$shell_rc" 2>/dev/null; then
    cat >> "$shell_rc" <<'EOF'

# my-codex managed PATH
case ":$PATH:" in
  *":$HOME/.codex/bin:"*) ;;
  *) export PATH="$HOME/.codex/bin:$PATH" ;;
esac
EOF
  fi
done
echo "  Codex wrapper, hooks, and PATH defaults installed"

echo "[5/7] Registering MCP servers..."
if command -v codex >/dev/null 2>&1; then
  MCP_LIST="$(codex mcp list 2>/dev/null || true)"
  ensure_mcp_server() {
    local name="$1"
    shift
    if printf '%s\n' "$MCP_LIST" | grep -qE "^${name}[[:space:]]"; then
      echo "  ${name} already registered"
      return
    fi
    codex mcp add "$name" "$@" 2>/dev/null || echo "  WARNING: failed to register ${name}"
  }
  ensure_mcp_server context7 --url https://mcp.context7.com/mcp
  ensure_mcp_server exa --url "https://mcp.exa.ai/mcp?tools=web_search_exa"
  ensure_mcp_server grep_app --url https://mcp.grep.app
  echo "  MCP registration checked (context7, exa, grep_app)"
else
  echo "  codex not found -- MCP servers will be registered when codex is installed"
fi

# Serena and Headroom are stdio servers, registered as config.toml tables rather
# than through `codex mcp add`: the CLI's add subcommand has no flag for
# startup_timeout_sec, and Serena's first launch (language-server boot) routinely
# exceeds the default. Writing the tables directly also means registration lands
# on a machine where the codex binary is not installed yet.
#
# Appended as top-level tables at EOF, which is safe for tables (unlike bare
# keys — see the compact_prompt note above).
#
# When the table is already present its body is REFRESHED in place to match the
# keys below. An append-once guard looked safer, but it meant every key added
# here after the first install never reached a machine that already had the
# table — the same defect class as #92/#95. Only the body between this table's
# header and the next table header is rewritten; every other byte of
# config.toml, including the blank lines that separate tables, is preserved.
#
# The refresh replaces the WHOLE body, so a key or comment hand-added inside an
# installer-owned table does not survive it. That is the deliberate trade for
# making added keys reach existing installs. A table whose header line is not an
# exact match (a trailing comment, odd spacing) reads as hand-managed and is
# skipped untouched, which is the escape hatch for anyone who wants to own one.
ensure_mcp_server_toml() {
  local name="$1"
  shift
  if grep -qE "^\[mcp_servers\.${name}\]" "$CONFIG_FILE" 2>/dev/null; then
    local desired current
    desired=$(printf '%s\n' "$@")
    current=$(awk -v hdr="[mcp_servers.${name}]" '
      $0 == hdr { in_table = 1; next }
      in_table && /^\[/ { in_table = 0 }
      in_table && NF { print }
    ' "$CONFIG_FILE")
    if [ "$current" = "$desired" ]; then
      echo "  ${name} already registered in config.toml"
      return
    fi
    # Rewrite only the lines between this header and the next table header.
    local hdr_ln end_ln total blanks tmp i
    hdr_ln=$(awk -v hdr="[mcp_servers.${name}]" '$0 == hdr { print NR; exit }' "$CONFIG_FILE")
    if [ -z "$hdr_ln" ]; then
      # Header matched the grep but not an exact line (trailing comment, odd
      # spacing): a hand-edited table, so leave it exactly as the user wrote it.
      echo "  ${name} already registered in config.toml (custom header, left as is)"
      return
    fi
    total=$(awk 'END { print NR }' "$CONFIG_FILE")
    end_ln=$(awk -v s="$hdr_ln" 'NR > s && (/^\[/ || $0 == "# >>> my-codex skill catalog >>>") { print NR; exit }' "$CONFIG_FILE")
    [ -n "$end_ln" ] || end_ln=$((total + 1))
    # Blank lines trailing the old body are the separator before the next table;
    # re-emit exactly as many so the rest of the file stays byte-identical.
    blanks=$(awk -v s="$hdr_ln" -v e="$end_ln" '
      NR > s && NR < e { if (NF == 0) n++; else n = 0 }
      END { print n + 0 }
    ' "$CONFIG_FILE")
    tmp="${CONFIG_FILE}.my-codex.$$"
    {
      awk -v e="$hdr_ln" 'NR <= e' "$CONFIG_FILE"
      printf '%s\n' "$@"
      i=0
      while [ "$i" -lt "$blanks" ]; do printf '\n'; i=$((i + 1)); done
      awk -v e="$end_ln" 'NR >= e' "$CONFIG_FILE"
    } > "$tmp" && mv "$tmp" "$CONFIG_FILE"
    echo "  ${name} config.toml table refreshed"
    return
  fi
  {
    printf '\n[mcp_servers.%s]\n' "$name"
    printf '%s\n' "$@"
  } >> "$CONFIG_FILE"
  echo "  ${name} registered in config.toml"
}

# --project-from-cwd: index whatever repo the session was started in, no
# per-project activation step. --context=codex: Serena's Codex tool profile
# (contexts/codex.yml, shipped with serena-agent 1.7.0).
# --open-web-dashboard False: Codex spawns this server, so a browser tab popping
# up on every session start is noise. The dashboard itself stays ENABLED and
# reachable at http://localhost:24282/dashboard/index.html — only the autoload
# is off, which is what upstream recommends.
if [ "$INSTALL_SERENA" = "1" ]; then
  ensure_mcp_server_toml serena \
    'command = "serena"' \
    'args = ["start-mcp-server", "--project-from-cwd", "--context=codex", "--open-web-dashboard", "False"]' \
    'startup_timeout_sec = 15'
else
  echo "  Serena MCP registration: SKIPPED"
fi
# headroom_compress / headroom_retrieve / headroom_stats over stdio. The
# `headroom wrap` proxy mode works (including on a subscription login) but is
# deliberately not automated: Codex cannot reach the API at all while the proxy
# is down, so starting one by default would make every session depend on it.
# README documents the manual opt-in.
# default_tools_approval_mode = "approve" (never prompt): headroom publishes no
# MCP annotations, so Codex's default per-server mode `auto` treats every tool as
# needing approval — interactive sessions prompt on each headroom_compress /
# headroom_retrieve / headroom_stats call, and `codex exec` (approval_policy
# never) skips them outright. The server is local and only reads and compresses
# the transcript, so there is nothing to gate.
if [ "$INSTALL_HEADROOM" = "1" ]; then
  ensure_mcp_server_toml headroom \
    'command = "headroom"' \
    'args = ["mcp", "serve"]' \
    'default_tools_approval_mode = "approve"'
else
  echo "  Headroom MCP registration: SKIPPED"
fi

echo "[6/7] Installing companion tools..."
echo "  [6a] ast-grep..."
if command -v ast-grep >/dev/null 2>&1; then
  echo "    ast-grep already installed"
else
  npm i -g @ast-grep/cli@0.45.3 2>/dev/null || echo "    WARNING: ast-grep install failed"
fi
echo "  [6b] codeburn (AI token/cost tracker; reads ~/.codex/sessions read-only)..."
if [ "$INSTALL_CODEBURN" = "0" ]; then
  echo "    SKIPPED"
elif command -v codeburn >/dev/null 2>&1; then
  echo "    codeburn already installed"
else
  npm i -g codeburn@0.9.25 2>/dev/null || echo "    WARNING: codeburn install failed"
fi

echo "  [6c] uv (Python tool runner for the Serena/Headroom MCP servers)..."
if [ "$INSTALL_SERENA" = "0" ] && [ "$INSTALL_HEADROOM" = "0" ]; then
  echo "    SKIPPED"
elif command -v uv >/dev/null 2>&1; then
  echo "    uv already installed"
else
  # Astral's official installer drops uv in ~/.local/bin. Non-fatal: a machine
  # without it still gets a complete Codex install, only without the two Python
  # MCP servers, and the config.toml entries start working once uv is present.
  curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1 \
    || echo "    WARNING: uv install failed; Serena and Headroom will not be installed"
fi
if [ "$INSTALL_SERENA" = "1" ] || [ "$INSTALL_HEADROOM" = "1" ]; then
  append_path_once "$HOME/.local/bin" || true
fi

# `uv tool install` is idempotent by itself, but it still resolves and reports
# on every run; the `uv tool list` guard keeps a re-install quiet and offline.
# $2 is the DISTRIBUTION name, not the command name: `uv tool list` prints the
# distribution and its pinned version at the start of a line
# (`serena-agent v1.7.0`) and indents the commands it provides below it
# (`- serena`). Matching on a command name would never hit, and the tool would
# be reinstalled on every run. The guard is version-aware: it derives the
# pinned version from $3 (the text after the last `==` in the spec) and only
# skips when that exact version is already installed, so bumping the pin
# (e.g. serena-agent==1.7.0 -> 1.8.0) upgrades an existing install instead of
# being silently skipped because the distribution name alone still matched.
ensure_uv_tool() {
  local label="$1" dist="$2" spec="$3"
  if ! command -v uv >/dev/null 2>&1; then
    echo "    WARNING: uv unavailable; skipping ${label}"
    return
  fi
  local version="${spec##*==}"
  local version_re="${version//./\\.}"
  if uv tool list 2>/dev/null | grep -qE "^${dist} v${version_re}\$"; then
    echo "    ${label} already installed"
    return
  fi
  uv tool install --python 3.13 "$spec" >/dev/null 2>&1 \
    || echo "    WARNING: ${label} install failed"
}

echo "  [6d] serena (symbol-level code navigation MCP server)..."
if [ "$INSTALL_SERENA" = "1" ]; then
  ensure_uv_tool "serena" serena-agent "serena-agent==1.7.0"
else
  echo "    SKIPPED"
fi
echo "  [6e] headroom (context compression MCP server)..."
if [ "$INSTALL_HEADROOM" = "1" ]; then
  ensure_uv_tool "headroom" headroom-ai "headroom-ai[all]==0.40.0"
else
  echo "    SKIPPED"
fi

echo "  [6f] shared local dashboards (reused across agent harnesses)..."
shared_service_args=()
[ "$INSTALL_CODEBURN" = "1" ] && shared_service_args+=(codeburn)
[ "$INSTALL_HEADROOM" = "1" ] && shared_service_args+=(headroom)
if [ "${#shared_service_args[@]}" -gt 0 ]; then
  bash "$REPO_ROOT/scripts/ensure-shared-local-services.sh" "${shared_service_args[@]}" || \
    echo "    WARNING: shared local dashboard setup failed"
else
  echo "    SKIPPED"
fi

LC_ALL=C sort -u "$TMP_MANIFEST" > "$MANIFEST_FILE"
printf '%s\n' "$INSTALLING_VERSION" > "$VERSION_FILE"
echo "$REPO_ROOT" > "$CODEX_ROOT/.my-codex-repo-path" 2>/dev/null || true

echo "  [6g] skill catalog exposure..."
SKILL_CATALOG="$CODEX_ROOT/bin/my-codex-skills"
if [ -n "$SKILL_PROFILE_OVERRIDE" ]; then
  "$SKILL_CATALOG" set-profile "$SKILL_PROFILE_OVERRIDE"
elif [ -f "$CODEX_ROOT/my-codex/skill-catalog-state.json" ]; then
  "$SKILL_CATALOG" apply
elif [ "$INSTALLED_VERSION" = "none" ]; then
  if [ "$SKIP_ECC" = "1" ] || [ "$SKIP_GSTACK" = "1" ] || [ "$SKIP_SUPERPOWERS" = "1" ] || [ "$SKIP_ARCHIFY" = "1" ]; then
    echo "    Reduced-source install: preserving exposure for installed components"
  else
    "$SKILL_CATALOG" set-profile core
  fi
elif [ -t 0 ] && [ "${CI+x}" != "x" ] && [ "$ASSUME_YES" = "0" ]; then
  printf "Skill exposure profile: core / legacy / full [core]: "
  if ! IFS= read -r skill_profile_answer; then skill_profile_answer="legacy"; fi
  skill_profile_answer="${skill_profile_answer:-core}"
  case "$skill_profile_answer" in
    core|legacy|full) "$SKILL_CATALOG" set-profile "$skill_profile_answer" ;;
    *) echo "Invalid profile; preserving legacy exposure."; "$SKILL_CATALOG" set-profile legacy ;;
  esac
else
  echo "    Existing noninteractive install: preserving current skill exposure"
fi

if { [ "$SKILL_LANES_SOURCE" = "flag" ] || [ "$SKILL_LANES_SOURCE" = "env" ]; } && \
   [ "$SKILL_PROFILE_OVERRIDE" != "legacy" ] && [ "$SKILL_PROFILE_OVERRIDE" != "full" ]; then
  "$SKILL_CATALOG" set-profile core
  if [ -n "$SKILL_LANES" ]; then
    # shellcheck disable=SC2086
    "$SKILL_CATALOG" enable $SKILL_LANES
  fi
fi

echo ""
echo "[7/7] Verification"
echo "  Core agents:   $(find "$CODEX_ROOT/agents" -maxdepth 1 -type f -name '*.toml' 2>/dev/null | wc -l | tr -d ' ') files"
echo "  Active packs:  $(find "$CODEX_ROOT/agents" -maxdepth 1 -type l -name '*.toml' 2>/dev/null | wc -l | tr -d ' ') linked files"
echo "  Agent packs:   $(find "$CODEX_ROOT/agent-packs" -name '*.toml' 2>/dev/null | wc -l | tr -d ' ') files"
echo "  Enabled packs: $(format_enabled_packs "$CODEX_ROOT/enabled-agent-packs.txt")"
echo "  Skills:        ${managed_skills} installed"
if [ "$extra_skills" -gt 0 ]; then
  echo "  Extra skills:  ${extra_skills} preserved under ~/.codex/skills"
fi
echo "  AGENTS.md:     $(test -f "$CODEX_ROOT/AGENTS.md" && echo 'OK' || echo 'MISSING')"
echo "  config.toml:   $(grep -q 'multi_agent' "$CODEX_ROOT/config.toml" 2>/dev/null && echo 'OK' || echo 'NEEDS CONFIG')"
echo "  hooks flag:    $(features_table_has_hooks "$CODEX_ROOT/config.toml" true 2>/dev/null && echo 'OK' || echo 'NEEDS CONFIG')"
echo "  hooksPath:     $(git config --global --get core.hooksPath 2>/dev/null || echo 'UNSET')"
echo "  Codex attr:    $(git config --global --get my-codex.codexAttribution 2>/dev/null || echo 'UNSET')"
echo "  version:       $(cat "$VERSION_FILE" 2>/dev/null || echo 'unknown')"
echo "  codex:         $(command -v codex >/dev/null 2>&1 && echo "OK ($(codex --version 2>/dev/null))" || echo 'NOT INSTALLED')"
if [ "$INSTALL_SERENA" = "1" ] || [ "$INSTALL_HEADROOM" = "1" ]; then
  echo "  uv:            $(command -v uv >/dev/null 2>&1 && echo "OK ($(uv --version 2>/dev/null))" || echo 'MISSING')"
else
  echo "  uv:            SKIPPED (optional tools declined)"
fi
verify_installed_tools "$CODEX_ROOT" "$INSTALL_SERENA" "$INSTALL_HEADROOM" "$INSTALL_CODEBURN"
echo ""
echo "=== Install complete ==="
echo ""
echo "Re-run the same install command later to refresh to the latest published main branch."
if [ -n "${MY_CODEX_BOOTSTRAP_SOURCE:-}" ]; then
  echo "Bootstrap source: ${MY_CODEX_BOOTSTRAP_SOURCE}"
fi
echo "Only my-codex-managed files tracked in $MANIFEST_FILE are replaced; custom files are preserved."
echo "Skill files owned by other harnesses under ~/.agents/skills and ~/.claude/skills are preserved."
echo "Manage Codex skill exposure with: ~/.codex/bin/my-codex-skills status"
echo ""
echo "Recommended agent packs are auto-activated on first install and remembered in:"
echo "  ~/.codex/enabled-agent-packs.txt"
echo "Or manage them with:"
echo "  ~/.codex/bin/my-codex-packs status"
echo "  ~/.codex/bin/my-codex-packs enable marketing"
