#!/usr/bin/env bash
set -euo pipefail

STATE_DIR="${STATE_DIR:-$HOME/.local/state/gh-comment-watcher}"
STATE_FILE="${STATE_FILE:-$STATE_DIR/repo-comment-watcher.json}"
LOCK_FILE="${LOCK_FILE:-$STATE_DIR/repo-comment-watcher.lock}"

COMMENT_REPO="${COMMENT_REPO:-OWNER/REPO}"
COMMAND_TRIGGERS="${COMMAND_TRIGGERS:-/assistant}"
MENTION_TRIGGERS="${MENTION_TRIGGERS:-@assistant,@maintainer}"
FRIEND_MODE="${FRIEND_MODE:-true}"
FRIEND_LOGIN="${FRIEND_LOGIN:-collaborator}"
FRIEND_TAG="${FRIEND_TAG:-/collaborator}"
FRIEND_REPLY_ON_AUTHOR="${FRIEND_REPLY_ON_AUTHOR:-false}"
BOT_LOGIN="${BOT_LOGIN:-assistant[bot]}"
BOT_LOGINS="${BOT_LOGINS:-assistant,assistant[bot]}"
IGNORE_BOT_AUTHORS="${IGNORE_BOT_AUTHORS:-true}"
BOT_IGNORE_LOGINS="${BOT_IGNORE_LOGINS:-collaborator,collaborator[bot]}"
REPLY_OPEN_ITEMS_ONLY="${REPLY_OPEN_ITEMS_ONLY:-true}"
ALLOW_SELF_TRIGGER="${ALLOW_SELF_TRIGGER:-false}"
MAX_EVENTS="${MAX_EVENTS:-20}"
MAX_REPLIES_PER_24H="${MAX_REPLIES_PER_24H:-20}"
QUOTA_WINDOW_SECONDS="${QUOTA_WINDOW_SECONDS:-86400}"
DRY_RUN="${DRY_RUN:-false}"

OPENCLAW_PROFILE="${OPENCLAW_PROFILE:-main}"
OPENCLAW_ENTRY="${OPENCLAW_ENTRY:-$HOME/openclaw.mjs}"

GH_BIN="${GH_BIN:-gh}"
SLACK_NOTIFY_ENABLED="${SLACK_NOTIFY_ENABLED:-true}"
SLACK_BOT_TOKEN="${SLACK_BOT_TOKEN:-}"
SLACK_NOTIFY_CHANNEL="${SLACK_NOTIFY_CHANNEL:-}"
SLACK_NOTIFY_FALLBACK_USER="${SLACK_NOTIFY_FALLBACK_USER:-}"
QUOTA_STATE_FILE="${QUOTA_STATE_FILE:-$STATE_DIR/reply-quota.json}"
QUOTA_LOCK_FILE="${QUOTA_LOCK_FILE:-$STATE_DIR/reply-quota.lock}"

log() {
  printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

slack_notify() {
  local text="$1"
  local resp ok err dm_resp dm_chan
  [[ "$SLACK_NOTIFY_ENABLED" == "true" ]] || return 0
  if [[ -z "$SLACK_BOT_TOKEN" || -z "$SLACK_NOTIFY_CHANNEL" ]]; then
    log "slack notify skipped: missing token/channel"
    return 0
  fi
  resp="$(curl -sS -X POST "https://slack.com/api/chat.postMessage" \
    -H "Authorization: Bearer $SLACK_BOT_TOKEN" \
    -H "Content-Type: application/json; charset=utf-8" \
    --data "$(jq -cn --arg ch "$SLACK_NOTIFY_CHANNEL" --arg t "$text" '{channel:$ch,text:$t}')" \
  )" || {
    log "slack notify failed: curl error"
    return 0
  }
  ok="$(jq -r '.ok // false' <<<"$resp" 2>/dev/null || echo false)"
  if [[ "$ok" != "true" ]]; then
    err="$(jq -r '.error // "unknown_error"' <<<"$resp" 2>/dev/null || echo unknown_error)"
    log "slack notify failed: $err"
    if [[ "$err" == "not_in_channel" && -n "$SLACK_NOTIFY_FALLBACK_USER" ]]; then
      dm_resp="$(curl -sS -X POST "https://slack.com/api/conversations.open" \
        -H "Authorization: Bearer $SLACK_BOT_TOKEN" \
        -H "Content-Type: application/json; charset=utf-8" \
        --data "$(jq -cn --arg u "$SLACK_NOTIFY_FALLBACK_USER" '{users:$u}')" \
      )" || true
      dm_chan="$(jq -r '.channel.id // ""' <<<"$dm_resp" 2>/dev/null || true)"
      if [[ -n "$dm_chan" ]]; then
        curl -sS -X POST "https://slack.com/api/chat.postMessage" \
          -H "Authorization: Bearer $SLACK_BOT_TOKEN" \
          -H "Content-Type: application/json; charset=utf-8" \
          --data "$(jq -cn --arg ch "$dm_chan" --arg t "$text" '{channel:$ch,text:$t}')" \
          >/dev/null || true
      fi
    fi
  fi
}

require_bin() {
  command -v "$1" >/dev/null 2>&1 || {
    log "missing required binary: $1"
    exit 1
  }
}

run_agent_prompt() {
  local session_id="$1"
  local prompt="$2"
  local cmd=(node "$OPENCLAW_ENTRY")
  if [[ -n "$OPENCLAW_PROFILE" ]]; then
    cmd+=(--profile "$OPENCLAW_PROFILE")
  fi
  cmd+=(agent --session-id "$session_id" --message "$prompt" --json)
  "${cmd[@]}" 2>/dev/null
}

is_self_author() {
  local author="$1"
  IFS=',' read -r -a bots <<<"$BOT_LOGINS"
  for b in "${bots[@]}"; do
    b="$(printf '%s' "$b" | xargs)"
    [[ -z "$b" ]] && continue
    [[ "$author" == "$b" ]] && return 0
  done
  [[ -n "$BOT_LOGIN" && "$author" == "$BOT_LOGIN" ]]
}

is_ignored_bot_author() {
  local author="$1"
  local author_lc bot_lc
  [[ "$IGNORE_BOT_AUTHORS" == "true" ]] || return 1
  author_lc="$(printf '%s' "$author" | tr '[:upper:]' '[:lower:]')"
  if [[ "$author_lc" == *"[bot]" ]]; then
    return 0
  fi
  IFS=',' read -r -a bots <<<"$BOT_IGNORE_LOGINS"
  for b in "${bots[@]}"; do
    bot_lc="$(printf '%s' "$b" | xargs | tr '[:upper:]' '[:lower:]')"
    [[ -z "$bot_lc" ]] && continue
    [[ "$author_lc" == "$bot_lc" ]] && return 0
  done
  return 1
}

is_open_item() {
  local kind="$1"
  local repo="$2"
  local number="$3"
  local state=""
  if [[ "$kind" == "issue_comment" ]]; then
    state="$($GH_BIN api "repos/$repo/issues/$number" --jq '.state' 2>/dev/null || echo "unknown")"
  else
    state="$($GH_BIN api "repos/$repo/pulls/$number" --jq '.state' 2>/dev/null || echo "unknown")"
  fi
  [[ "${state^^}" == "OPEN" ]]
}

quota_prune_locked() {
  local now cutoff tmp
  now="$(date -u +%s)"
  cutoff=$((now - QUOTA_WINDOW_SECONDS))
  if [[ ! -f "$QUOTA_STATE_FILE" ]]; then
    jq -n '{epochs:[]}' > "$QUOTA_STATE_FILE"
    chmod 600 "$QUOTA_STATE_FILE"
  fi
  tmp="$(mktemp)"
  jq -c --argjson c "$cutoff" '
    .epochs = ((.epochs // []) | map(tonumber) | map(select(. >= $c)))
  ' "$QUOTA_STATE_FILE" > "$tmp" 2>/dev/null || echo '{"epochs":[]}' > "$tmp"
  mv "$tmp" "$QUOTA_STATE_FILE"
  chmod 600 "$QUOTA_STATE_FILE"
}

quota_can_reply() {
  local count oldest wake
  exec 8>"$QUOTA_LOCK_FILE"
  flock -x 8
  quota_prune_locked
  count="$(jq -r '(.epochs // []) | length' "$QUOTA_STATE_FILE" 2>/dev/null || echo 0)"
  QUOTA_COUNT="$count"
  if (( count >= MAX_REPLIES_PER_24H )); then
    oldest="$(jq -r '(.epochs // [] | sort | .[0]) // empty' "$QUOTA_STATE_FILE" 2>/dev/null || true)"
    wake=$((oldest + QUOTA_WINDOW_SECONDS))
    QUOTA_WAKE_EPOCH="$wake"
    QUOTA_WAKE_ISO="$(date -u -d "@$wake" +'%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo "unknown")"
    return 1
  fi
  return 0
}

quota_record_reply() {
  local now tmp
  now="$(date -u +%s)"
  exec 8>"$QUOTA_LOCK_FILE"
  flock -x 8
  quota_prune_locked
  tmp="$(mktemp)"
  jq -c --argjson now "$now" '.epochs = ((.epochs // []) + [$now])' "$QUOTA_STATE_FILE" > "$tmp" 2>/dev/null || echo "{\"epochs\":[${now}]}" > "$tmp"
  mv "$tmp" "$QUOTA_STATE_FILE"
  chmod 600 "$QUOTA_STATE_FILE"
}

require_bin "$GH_BIN"
require_bin jq
require_bin node
require_bin curl

if [[ "$COMMENT_REPO" != */* ]]; then
  log "COMMENT_REPO must be owner/repo, got: $COMMENT_REPO"
  exit 1
fi

mkdir -p "$STATE_DIR"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  log "watcher already running; exiting"
  exit 0
fi

if [[ ! -f "$STATE_FILE" ]]; then
  now_iso="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
  jq -n --arg c "$now_iso" --arg lid "" '{cursor:$c,last_id:$lid}' > "$STATE_FILE"
  chmod 600 "$STATE_FILE"
  log "initialized state cursor at $now_iso"
fi

cursor="$(jq -r '.cursor // "1970-01-01T00:00:00Z"' "$STATE_FILE")"
last_id="$(jq -r '.last_id // ""' "$STATE_FILE")"

events_file="$(mktemp)"
trap 'rm -f "$events_file"' EXIT

if issue_json="$($GH_BIN api --method GET "repos/$COMMENT_REPO/issues/comments?since=$cursor&per_page=100" --paginate 2>/dev/null)"; then
  jq -c --arg repo "$COMMENT_REPO" '
    .[]
    | {
        id,
        created_at,
        repo: $repo,
        number: ((.html_url | capture("/(issues|pull)/(?<n>[0-9]+)").n) | tonumber),
        author: (.user.login // "unknown"),
        body: (.body // ""),
        html_url,
        kind: (if (.html_url | contains("/pull/")) then "pr_issue_comment" else "issue_comment" end)
      }
  ' <<<"$issue_json" >> "$events_file" || true
fi

if review_json="$($GH_BIN api --method GET "repos/$COMMENT_REPO/pulls/comments?since=$cursor&per_page=100" --paginate 2>/dev/null)"; then
  jq -c --arg repo "$COMMENT_REPO" '
    .[]
    | {
        id,
        created_at,
        repo: $repo,
        number: (.pull_request_url | split("/")[-1] | tonumber),
        author: (.user.login // "unknown"),
        body: (.body // ""),
        html_url,
        kind: "pr_review_comment"
      }
  ' <<<"$review_json" >> "$events_file" || true
fi

if [[ ! -s "$events_file" ]]; then
  log "no new repo comments since $cursor"
  exit 0
fi

json_events="$(jq -s --arg c "$cursor" --arg lid "$last_id" '
  sort_by(.created_at, .id)
  | map(select((.created_at > $c) or (.created_at == $c and ((.id|tostring) > $lid))))
' "$events_file")"

count="$(jq 'length' <<<"$json_events")"
if [[ "$count" -eq 0 ]]; then
  log "no unseen repo comments after cursor filtering"
  exit 0
fi

processed=0
current_cursor="$cursor"
current_last_id="$last_id"
quota_alerted=0

while IFS= read -r ev; do
  [[ -z "$ev" ]] && continue

  ev_id="$(jq -r '.id' <<<"$ev")"
  ev_created="$(jq -r '.created_at' <<<"$ev")"
  ev_repo="$(jq -r '.repo' <<<"$ev")"
  ev_number="$(jq -r '.number' <<<"$ev")"
  ev_author="$(jq -r '.author // "unknown"' <<<"$ev")"
  ev_body="$(jq -r '.body // ""' <<<"$ev")"
  ev_url="$(jq -r '.html_url' <<<"$ev")"
  ev_kind="$(jq -r '.kind' <<<"$ev")"

  current_cursor="$ev_created"
  current_last_id="$ev_id"

  body_lc="$(printf '%s' "$ev_body" | tr '[:upper:]' '[:lower:]')"
  matched=0
  IFS=',' read -r -a command_triggers <<<"$COMMAND_TRIGGERS"
  for trig in "${command_triggers[@]}"; do
    t="$(printf '%s' "$trig" | xargs)"
    [[ -z "$t" ]] && continue
    t_lc="$(printf '%s' "$t" | tr '[:upper:]' '[:lower:]')"
    if [[ "$body_lc" == *"$t_lc"* ]]; then
      matched=1
      break
    fi
  done
  IFS=',' read -r -a mention_triggers <<<"$MENTION_TRIGGERS"
  for m in "${mention_triggers[@]}"; do
    mt="$(printf '%s' "$m" | xargs)"
    [[ -z "$mt" ]] && continue
    mt_lc="$(printf '%s' "$mt" | tr '[:upper:]' '[:lower:]')"
    if [[ "$body_lc" == *"$mt_lc"* ]]; then
      matched=1
      break
    fi
  done
  if [[ "$FRIEND_MODE" == "true" && "$FRIEND_REPLY_ON_AUTHOR" == "true" && "$ev_author" == "$FRIEND_LOGIN" ]]; then
    matched=1
  fi
  [[ "$matched" -eq 1 ]] || continue

  if is_self_author "$ev_author" && [[ "$ALLOW_SELF_TRIGGER" != "true" ]]; then
    log "skip self-trigger event: repo=$ev_repo number=$ev_number author=$ev_author id=$ev_id"
    continue
  fi

  if is_ignored_bot_author "$ev_author"; then
    log "skip bot-authored trigger: repo=$ev_repo number=$ev_number author=$ev_author id=$ev_id"
    continue
  fi

  if [[ "$REPLY_OPEN_ITEMS_ONLY" == "true" ]] && ! is_open_item "$ev_kind" "$ev_repo" "$ev_number"; then
    continue
  fi

  if [[ "$DRY_RUN" != "true" ]] && ! quota_can_reply; then
    log "reply limit reached ($QUOTA_COUNT/$MAX_REPLIES_PER_24H); next slot at $QUOTA_WAKE_ISO"
    if [[ "$quota_alerted" -eq 0 ]]; then
      slack_notify "watcher rate limit reached: $QUOTA_COUNT/$MAX_REPLIES_PER_24H in rolling 24h. Next reply slot at $QUOTA_WAKE_ISO."
      quota_alerted=1
    fi
    continue
  fi

  scope="Issue"
  [[ "$ev_kind" == pr_* ]] && scope="PR"

  prompt=$(cat <<PROMPT
You are an assistant responding on GitHub.
Repository: $ev_repo
$scope: #$ev_number
Comment URL: $ev_url
Comment Author: @$ev_author
Comment Kind: $ev_kind
Command Triggers: $COMMAND_TRIGGERS
Mention Triggers: $MENTION_TRIGGERS
Friend Mode: $FRIEND_MODE (friend @$FRIEND_LOGIN, tag $FRIEND_TAG)

Comment text:
$ev_body

Instructions:
- Write a concise technical reply for this thread.
- Treat /collaborator as a collaboration handoff tag and coordinate directly with $FRIEND_TAG when present.
- If asked to take action, list immediate next steps.
- Do not claim actions you did not perform.
PROMPT
)

  safe_repo="$(printf '%s' "$ev_repo" | sed 's#[^A-Za-z0-9_-]#-#g')"
  session_id="github-comment-${safe_repo}-${ev_number}"
  if ! agent_json="$(run_agent_prompt "$session_id" "$prompt")"; then
    log "agent call failed for $ev_repo #$ev_number event_id=$ev_id"
    continue
  fi

  reply="$(jq -r '.result.payloads[0].text // empty' <<<"$agent_json")"
  [[ -n "$reply" ]] || continue
  reply="${reply//@$FRIEND_LOGIN/$FRIEND_TAG}"
  if [[ "$reply" != *"$FRIEND_TAG"* ]]; then
    reply="${reply}"$'\n\n'"$FRIEND_TAG please help review."
  fi
  reply="${reply//@$FRIEND_LOGIN/$FRIEND_TAG}"

  if [[ "$DRY_RUN" == "true" ]]; then
    log "dry-run: would reply to $ev_kind $ev_repo #$ev_number event_id=$ev_id"
    slack_notify "watcher dry-run: would reply on $ev_repo #$ev_number ($ev_kind) - $ev_url"
  else
    post_url=""
    if [[ "$ev_kind" == "pr_review_comment" ]]; then
      post_resp="$($GH_BIN api --method POST "repos/$ev_repo/pulls/$ev_number/comments/$ev_id/replies" -f "body=$reply" 2>/dev/null || true)"
      post_url="$(jq -r '.html_url // empty' <<<"$post_resp" 2>/dev/null || true)"
      if [[ -z "$post_url" ]]; then
        post_resp="$($GH_BIN api --method POST "repos/$ev_repo/issues/$ev_number/comments" -f "body=$reply" 2>/dev/null || true)"
        post_url="$(jq -r '.html_url // empty' <<<"$post_resp" 2>/dev/null || true)"
      fi
    else
      post_resp="$($GH_BIN api --method POST "repos/$ev_repo/issues/$ev_number/comments" -f "body=$reply" 2>/dev/null || true)"
      post_url="$(jq -r '.html_url // empty' <<<"$post_resp" 2>/dev/null || true)"
    fi
    log "replied to $ev_kind $ev_repo #$ev_number event_id=$ev_id"
    if [[ -n "$post_url" ]]; then
      slack_notify "watcher replied in GitHub $ev_repo #$ev_number ($ev_kind) for @$ev_author: $post_url (trigger: $ev_url)"
    else
      slack_notify "watcher replied in GitHub $ev_repo #$ev_number ($ev_kind) for @$ev_author (trigger: $ev_url)"
    fi
    quota_record_reply
  fi

  processed=$((processed + 1))
  if [[ "$processed" -ge "$MAX_EVENTS" ]]; then
    log "reached MAX_EVENTS=$MAX_EVENTS; stopping early"
    break
  fi
done < <(jq -c '.[]' <<<"$json_events")

state_tmp="${STATE_FILE}.tmp"
jq -n --arg c "$current_cursor" --arg lid "$current_last_id" '{cursor:$c,last_id:$lid}' > "$state_tmp"
mv "$state_tmp" "$STATE_FILE"
chmod 600 "$STATE_FILE"

log "run complete: processed=$processed cursor=$current_cursor last_id=$current_last_id"
