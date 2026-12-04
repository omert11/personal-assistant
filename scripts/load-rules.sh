#!/bin/bash
# Rules + local skills loader for personal-assistant plugin
# SessionStart hook — materialises:
#   rules/*.md          -> ~/.claude/rules/<name>.md
#   local-skills/<name>/ -> ~/.claude/skills/<name>/   (gitignored; credentials)
#
# Claude Code loads both user-level dirs natively, so this script prints
# nothing: any stdout would duplicate content already in context. Its only job
# is copy + prune. Each destination keeps a manifest so pruning only touches
# entries this plugin created (e.g. ctx7's context7.md is never removed).

set -e

# Plugin root: the hook sets CLAUDE_PLUGIN_ROOT (the installed plugin cache);
# a manual run falls back to the checkout this script lives in.
ROOT="${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"

# local-skills is gitignored, so the plugin cache only holds a snapshot taken
# at install time. Read it from the live marketplace directory (the repo
# checkout) when there is one; otherwise use the plugin root.
live_root() {
  local m="$HOME/.claude/plugins/known_marketplaces.json"
  [ -f "$m" ] && command -v jq >/dev/null 2>&1 || return 0
  jq -r '."personal-assistant" | select(.source.source == "directory") | .installLocation // empty' "$m" 2>/dev/null
}
LIVE=$(live_root || true)
SKILLS_ROOT="$ROOT"
[ -n "$LIVE" ] && [ -d "$LIVE/local-skills" ] && SKILLS_ROOT="$LIVE"

RULES_SRC="$ROOT/rules"
SKILLS_SRC="$SKILLS_ROOT/local-skills"
RULES_DST="$HOME/.claude/rules"
SKILLS_DST="$HOME/.claude/skills"

# Guard: with a wrong root both sources are missing. Pruning would then see an
# empty source set and delete every plugin-managed entry. Bail out first.
if [ ! -d "$RULES_SRC" ] && [ ! -d "$SKILLS_SRC" ]; then
  echo "load-rules: no source found under $ROOT; nothing loaded." >&2
  exit 0
fi

# prune <dst-dir> <current-names> — remove manifest entries no longer in the
# source, then rewrite the manifest.
prune() {
  local dst=$1 current=$2 manifest="$1/.personal-assistant-manifest" name
  if [ -f "$manifest" ]; then
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      printf '%s' "$current" | grep -qxF "$name" || rm -rf "${dst:?}/$name"
    done < "$manifest"
  fi
  printf '%s' "$current" | sort -u > "$manifest"
}

# --- rules ---------------------------------------------------------------
mkdir -p "$RULES_DST"
CURRENT=""
if [ -d "$RULES_SRC" ]; then
  for f in "$RULES_SRC"/*.md; do
    [ -f "$f" ] || continue
    dst="$RULES_DST/$(basename "$f")"
    if [ ! -f "$dst" ] || [ "$f" -nt "$dst" ]; then
      cp "$f" "$dst"
    fi
    CURRENT="$CURRENT$(basename "$f")
"
  done
fi
prune "$RULES_DST" "$CURRENT"

# --- local skills ----------------------------------------------------------
mkdir -p "$SKILLS_DST"
MANAGED=""
[ -f "$SKILLS_DST/.personal-assistant-manifest" ] && MANAGED=$(cat "$SKILLS_DST/.personal-assistant-manifest")
CURRENT=""
if [ -d "$SKILLS_SRC" ]; then
  for d in "$SKILLS_SRC"/*/; do
    [ -f "$d/SKILL.md" ] || continue
    name=$(basename "$d")
    dst="$SKILLS_DST/$name"
    # Never overwrite a skill this plugin did not create.
    if [ -e "$dst" ] && ! printf '%s' "$MANAGED" | grep -qxF "$name"; then
      echo "load-rules: ~/.claude/skills/$name exists and is not plugin-managed; skipped." >&2
      continue
    fi
    rm -rf "$dst"
    cp -R "$d" "$dst"
    CURRENT="$CURRENT$name
"
  done
fi
prune "$SKILLS_DST" "$CURRENT"

exit 0
