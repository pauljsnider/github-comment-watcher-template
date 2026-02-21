#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

(
  set -a
  source "$ROOT_DIR/config/discussion-watcher.env"
  set +a
  "$SCRIPT_DIR/discussion-watcher.sh"
)
(
  set -a
  source "$ROOT_DIR/config/repo-comment-watcher.env"
  set +a
  "$SCRIPT_DIR/repo-comment-watcher.sh"
)
