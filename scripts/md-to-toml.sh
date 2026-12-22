#!/bin/bash
# md-to-toml.sh — Convert Claude Code agent .md files to Codex CLI .toml format.
# Usage: md-to-toml.sh <input_dir> <output_dir>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
# shellcheck source=model-tiers.sh
source "$SCRIPT_DIR/model-tiers.sh"

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <input_dir> <output_dir>" >&2
  exit 1
fi

INPUT_DIR="${1%/}"
OUTPUT_DIR="${2%/}"

# Files to skip by basename
SKIP_FILES=("agent-teams-reference.md")

# Map a Claude model string OR a Codex-native tier ID to toml model +
# reasoning effort lines. The Codex-native cases let install.sh's omx
# staging round-trip cleanly: it injects $MODEL_TIER_HIGH (etc.) directly
# into the .md frontmatter when a file has no model: field, and that value
# must map back to its own tier here instead of falling through to default.
# Three input shapes reach this function and all three must be handled:
#   1. Pinned Claude IDs   — this repo's own agents (claude-opus-5, ...)
#   2. Bare tier aliases   — upstream oh-my-claudecode writes `model: opus`
#   3. Codex-native tiers  — install.sh's omx staging injects $MODEL_TIER_*
#
# Shapes 1 and 2 were previously absent for the current Claude generation, so
# `claude-opus-5`, `claude-fable-5-1`, and the bare `opus` / `haiku` aliases all
# fell through to default and were silently rewritten to MEDIUM — an opus-class
# agent demoted, a haiku-class agent promoted. Keep every generation listed:
# an unrecognised model here is a silent tier change, never an error.
map_model() {
  local m="$1"
  case "$m" in
    # Top tier: Fable/Opus class and the bare `opus` alias.
    # Superseded IDs stay listed — an agent still pinning claude-fable-5 should
    # land on the top tier, not fall through to the MEDIUM default.
    claude-fable-5-1|claude-fable-5|claude-mythos-5|claude-opus-5-5|claude-opus-5|claude-opus-4-8|claude-opus-4-7|claude-opus-4-6|claude-opus-4-5|opus|"$MODEL_TIER_HIGH")
      echo "model = \"$MODEL_TIER_HIGH\""
      echo "model_reasoning_effort = \"$MODEL_TIER_HIGH_EFFORT\""
      ;;
    # Workhorse tier: Sonnet class and the bare `sonnet` alias.
    claude-sonnet-5|claude-sonnet-4-6|claude-sonnet-4-5|sonnet|"$MODEL_TIER_MEDIUM")
      echo "model = \"$MODEL_TIER_MEDIUM\""
      echo "model_reasoning_effort = \"$MODEL_TIER_MEDIUM_EFFORT\""
      ;;
    # Cheap tier: Haiku class and the bare `haiku` alias.
    claude-haiku-4-5|haiku|"$MODEL_TIER_LOW")
      echo "model = \"$MODEL_TIER_LOW\""
      echo "model_reasoning_effort = \"$MODEL_TIER_LOW_EFFORT\""
      ;;
    *)
      # Unknown model: fall back to the workhorse tier, but say so on stderr.
      # Silence here is how the demotions above went unnoticed.
      echo "[md-to-toml] warning: unrecognised model '$m'; defaulting to $MODEL_TIER_MEDIUM" >&2
      echo "model = \"$MODEL_TIER_MEDIUM\""
      echo "model_reasoning_effort = \"$MODEL_TIER_MEDIUM_EFFORT\""
      ;;
  esac
}

# Map an agent name to its sandbox_mode (role-based). Applies to the 7
# omx-allowlisted agents (scripts/skill-allowlists.sh OMX_AGENT_ALLOWLIST);
# reviewer/advisor roles are read-only, everything else defaults to
# workspace-write (executor, test-engineer, debugger included).
map_sandbox_mode() {
  local n="$1"
  case "$n" in
    security-reviewer|code-reviewer|planner|architect)
      echo "read-only"
      ;;
    *)
      echo "workspace-write"
      ;;
  esac
}

# Map an agent name to a role-based model + reasoning-effort override
# (replaces map_model()'s tier-based lines entirely when it matches).
# Applies to the 8 omx-allowlisted agents (scripts/skill-allowlists.sh
# OMX_AGENT_ALLOWLIST), mirroring the Claude-side role tiering: workers run
# sonnet-class/medium, advisors run opus-class/high, and architect runs
# opus-class/xhigh for its deeper analysis role. Empty output means no
# override — caller falls through to map_model()'s tier-based value.
map_role_override() {
  local n="$1"
  case "$n" in
    executor|test-engineer|debugger|designer)
      echo "model = \"$MODEL_TIER_MEDIUM\""
      echo "model_reasoning_effort = \"medium\""
      ;;
    planner|security-reviewer|code-reviewer)
      echo "model = \"$MODEL_TIER_HIGH\""
      echo "model_reasoning_effort = \"high\""
      ;;
    architect)
      echo "model = \"$MODEL_TIER_HIGH\""
      echo "model_reasoning_effort = \"xhigh\""
      ;;
    *)
      echo ""
      ;;
  esac
}

strip_wrapping_quotes() {
  local value="$1"
  if [[ "$value" == \"*\" && "$value" == *\" ]]; then
    value="${value#\"}"
    value="${value%\"}"
  elif [[ "$value" == \'*\' ]]; then
    value="${value#\'}"
    value="${value%\'}"
  fi
  printf '%s' "$value"
}

extract_block_description() {
  local frontmatter="$1"
  printf '%s\n' "$frontmatter" | awk '
    /^description:[[:space:]]*\|[[:space:]]*$/ { capture = 1; next }
    capture {
      if ($0 ~ /^[^[:space:]].*:[[:space:]]*/) {
        exit
      }
      sub(/^[[:space:]]+/, "", $0)
      print
    }
  ' | paste -sd ' ' -
}

# Apply Claude→Codex API substitutions in body text (reads stdin, writes stdout).
apply_substitutions() {
  sed \
    -e 's/Agent(/spawn_agent(/g' \
    -e 's/Skill(skill:/$/g' \
    -e 's/SendMessage(/send_input(/g' \
    -e 's/subagent_type/agent_type/g'
}

process_file() {
  local src="$1"
  local basename
  local normalized
  basename="$(basename "$src")"
  normalized="$(mktemp)"
  tr -d '\r' < "$src" > "$normalized"

  # Skip known non-agent files
  for skip in "${SKIP_FILES[@]}"; do
    if [[ "$basename" == "$skip" ]]; then
      rm -f "$normalized"
      echo "  SKIP (blocklist): $src"
      return 0
    fi
  done

  # Must start with --- on line 1
  local first_line
  first_line="$(head -1 "$normalized")"
  if [[ "$first_line" != "---" ]]; then
    rm -f "$normalized"
    echo "  SKIP (no frontmatter): $src"
    return 0
  fi

  # Find line numbers of the two --- delimiters
  local delim_lines
  delim_lines=$(awk '/^---$/{print NR; count++; if(count==2) exit}' "$normalized")
  local line1 line2
  line1=$(echo "$delim_lines" | sed -n '1p')
  line2=$(echo "$delim_lines" | sed -n '2p')

  if [[ -z "$line2" ]]; then
    rm -f "$normalized"
    echo "  SKIP (unclosed frontmatter): $src"
    return 0
  fi

  # Extract frontmatter (lines between the two ---)
  local frontmatter
  frontmatter=$(awk "NR > $line1 && NR < $line2" "$normalized")

  # Parse fields from frontmatter
  local name description model

  name=$(echo "$frontmatter" | awk -F': ' '/^name:/{sub(/^name:[[:space:]]*/,"",$0); print; exit}')
  description=$(echo "$frontmatter" | awk '/^description:/{sub(/^description:[[:space:]]*/,"",$0); print; exit}')
  model=$(echo "$frontmatter" | awk '/^model:/{sub(/^model:[[:space:]]*/,"",$0); print; exit}')

  if [[ "$description" == "|" ]]; then
    description="$(extract_block_description "$frontmatter")"
  fi

  name="$(strip_wrapping_quotes "$name")"
  description="$(strip_wrapping_quotes "$description")"
  model="$(strip_wrapping_quotes "$model")"

  if [[ -z "$name" ]]; then
    name="${basename%.md}"
  fi

  # Extract body (everything after the second ---)
  local body_raw body
  body_raw=$(awk "NR > $line2" "$normalized")

  # Apply API substitutions
  body=$(echo "$body_raw" | apply_substitutions)

  # Strip non-printable control characters (except newline/tab) that break TOML
  body=$(echo "$body" | tr -d '\001-\010\013\014\016-\037\004')

  # Escape backslashes first (TOML treats \ as escape character in basic strings)
  body=$(echo "$body" | sed 's/\\/\\\\/g')
  # Then escape any literal """ sequences to prevent breaking TOML triple-quotes
  body=$(echo "$body" | sed 's/"""/\\"\\"\\"/g')

  # Determine output path, preserving relative directory structure
  local rel_path="${src#$INPUT_DIR/}"
  local out_path="$OUTPUT_DIR/${rel_path%.md}.toml"
  local out_dir
  out_dir="$(dirname "$out_path")"
  mkdir -p "$out_dir"

  # Build model lines (role-based override wins when it matches; otherwise
  # fall through to the tier-based value from map_model())
  local model_lines
  model_lines=$(map_role_override "$name")
  if [[ -z "$model_lines" ]]; then
    model_lines=$(map_model "$model")
  fi

  local sandbox_mode
  sandbox_mode=$(map_sandbox_mode "$name")

  # Escape double quotes in name/description for TOML basic strings
  name=$(echo "$name" | sed 's/"/\\"/g')
  description=$(echo "$description" | sed 's/"/\\"/g')

  # Write TOML
  {
    printf 'name = "%s"\n' "$name"
    printf 'description = "%s"\n' "$description"
    echo "$model_lines"
    printf 'sandbox_mode = "%s"\n' "$sandbox_mode"
    printf 'developer_instructions = """\n'
    printf '%s\n' "$body"
    printf '"""\n'
  } > "$out_path"
  rm -f "$normalized"

  echo "  OK: $src -> $out_path"
}

# Collect all .md files recursively (bash 3.2 compatible)
MD_FILES=()
while IFS= read -r -d '' f; do
  MD_FILES+=("$f")
done < <(find "$INPUT_DIR" -type f -name "*.md" -print0 | sort -z)

if [[ ${#MD_FILES[@]} -eq 0 ]]; then
  echo "No .md files found in $INPUT_DIR" >&2
  exit 1
fi

echo "Converting ${#MD_FILES[@]} .md files from '$INPUT_DIR' to '$OUTPUT_DIR'..."
echo ""

count_ok=0
count_skip=0

for f in "${MD_FILES[@]}"; do
  result=$(process_file "$f")
  echo "$result"
  if [[ "$result" == *"OK:"* ]]; then
    count_ok=$(( count_ok + 1 ))
  else
    count_skip=$(( count_skip + 1 ))
  fi
done

echo ""
echo "Done. Converted: $count_ok, Skipped: $count_skip"
