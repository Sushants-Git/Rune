#!/usr/bin/env bash
# Clone (or update) the pinned ghostty checkout used to build libghostty.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GHOSTTY_DIR="$REPO_ROOT/vendor/ghostty"
GHOSTTY_URL="https://github.com/ghostty-org/ghostty.git"
GHOSTTY_REF="$(cat "$REPO_ROOT/GHOSTTY_COMMIT")"

[[ "$GHOSTTY_REF" =~ ^[0-9a-f]{40}$ ]] || { echo "error: GHOSTTY_COMMIT must be a full commit SHA" >&2; exit 1; }

if [ ! -e "$GHOSTTY_DIR/.git" ]; then
  mkdir -p "$(dirname "$GHOSTTY_DIR")"
  # Cache restores may have populated ignored build outputs here already.
  git init "$GHOSTTY_DIR"
  git -C "$GHOSTTY_DIR" remote add origin "$GHOSTTY_URL"
fi

if git -C "$GHOSTTY_DIR" rev-parse --verify HEAD >/dev/null 2>&1 &&
   [ -n "$(git -C "$GHOSTTY_DIR" status --porcelain --untracked-files=normal)" ]; then
  echo "error: vendor/ghostty has local changes; preserve them before fetching" >&2
  exit 1
fi

# Rune's patches ride on the pin as one commit whose message names the patch
# contents, so the build scripts can tell a patched checkout from a stale one.
PATCH_ID="$(cat "$REPO_ROOT"/patches/ghostty-*.patch | shasum -a 256 | cut -d ' ' -f 1)"
if [ "$(git -C "$GHOSTTY_DIR" rev-parse --verify --quiet HEAD^ || true)" = "$GHOSTTY_REF" ] &&
   [ "$(git -C "$GHOSTTY_DIR" log -1 --format=%s)" = "rune patches $PATCH_ID" ]; then
  echo "ghostty already at $GHOSTTY_REF with Rune's patches"
  exit 0
fi

if ! git -C "$GHOSTTY_DIR" cat-file -e "$GHOSTTY_REF^{commit}" 2>/dev/null; then
  git -C "$GHOSTTY_DIR" fetch --no-tags --depth 1 "$GHOSTTY_URL" "$GHOSTTY_REF"
fi
git -C "$GHOSTTY_DIR" checkout --detach "$GHOSTTY_REF"
git -C "$GHOSTTY_DIR" apply --index "$REPO_ROOT"/patches/ghostty-*.patch
git -C "$GHOSTTY_DIR" -c user.name=rune -c user.email=rune@localhost -c commit.gpgsign=false \
  -c core.hooksPath=/dev/null commit --quiet --message "rune patches $PATCH_ID"

echo "ghostty checked out at $GHOSTTY_REF with Rune's patches"
