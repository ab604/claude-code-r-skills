#!/usr/bin/env bash
# Keep skills shared with python-skills identical to their canonical copies.
#
#   scripts/sync-shared-skills.sh          copy the latest canonical versions here
#   scripts/sync-shared-skills.sh --check  exit 1 if any copy differs (used in CI)
set -euo pipefail

SOURCE="https://raw.githubusercontent.com/ab604/python-skills/main/.claude/skills"
SHARED_SKILLS=(project-environments)

mode="${1:-sync}"
if [[ "$mode" != "sync" && "$mode" != "--check" ]]; then
  echo "usage: $0 [--check]" >&2
  exit 2
fi

cd "$(dirname "$0")/.."
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
status=0

for skill in "${SHARED_SKILLS[@]}"; do
  dest=".claude/skills/${skill}/SKILL.md"
  curl -fsSL "${SOURCE}/${skill}/SKILL.md" -o "$tmp"

  if [[ "$mode" == "--check" ]]; then
    if diff -u "$dest" "$tmp" > /dev/null; then
      echo "in sync: ${skill}"
    else
      echo "OUT OF SYNC: ${skill} (run scripts/sync-shared-skills.sh)" >&2
      diff -u "$dest" "$tmp" >&2 || true
      status=1
    fi
  else
    mkdir -p "$(dirname "$dest")"
    cp "$tmp" "$dest"
    echo "synced: ${skill}"
  fi
done

exit "$status"
