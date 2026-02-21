#!/usr/bin/env bash
set -euo pipefail

STATE_DIR="${STATE_DIR:-$HOME/.local/state/gh-comment-watcher}"
STATE_FILE="${STATE_FILE:-$STATE_DIR/discussion-watcher.json}"
LOCK_FILE="${LOCK_FILE:-$STATE_DIR/discussion-watcher.lock}"

DISCUSSION_REPO="${DISCUSSION_REPO:-OWNER/REPO}"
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
ALLOW_SELF_TRIGGER="${ALLOW_SELF_TRIGGER:-false}"
MAX_EVENTS="${MAX_EVENTS:-20}"
MAX_REPLIES_PER_24H="${MAX_REPLIES_PER_24H:-20}"
QUOTA_WINDOW_SECONDS="${QUOTA_WINDOW_SECONDS:-86400}"
MAX_DISCUSSIONS="${MAX_DISCUSSIONS:-25}"
MAX_COMMENTS_PER_DISCUSSION="${MAX_COMMENTS_PER_DISCUSSION:-50}"
MAX_REPLIES_PER_COMMENT="${MAX_REPLIES_PER_COMMENT:-50}"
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

require_bin "$GH_BIN"
require_bin jq
require_bin node
require_bin curl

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

if [[ "$DISCUSSION_REPO" != */* ]]; then
  log "DISCUSSION_REPO must be owner/repo, got: $DISCUSSION_REPO"
  exit 1
fi

owner="${DISCUSSION_REPO%%/*}"
repo="${DISCUSSION_REPO##*/}"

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

query="$(cat <<'GRAPHQL'
query($owner:String!, $name:String!, $discussions:Int!, $comments:Int!, $replies:Int!) {
  repository(owner:$owner, name:$name) {
    discussions(first:$discussions, orderBy:{field:UPDATED_AT, direction:DESC}) {
      nodes {
        id
        number
        title
        url
        createdAt
        updatedAt
        body
        author { login }
        comments(last:$comments) {
          nodes {
            id
            url
            createdAt
            updatedAt
            body
            author { login }
            replies(last:$replies) {
              nodes {
                id
                url
                createdAt
                updatedAt
                body
                author { login }
              }
            }
          }
        }
      }
    }
  }
}
GRAPHQL
)"

gql_json=""
fetch_ok=0
for attempt in 1 2 3; do
  if gql_json="$($GH_BIN api graphql -f query="$query" -f owner="$owner" -f name="$repo" -F discussions="$MAX_DISCUSSIONS" -F comments="$MAX_COMMENTS_PER_DISCUSSION" -F replies="$MAX_REPLIES_PER_COMMENT" 2>&1)"; then
    fetch_ok=1
    break
  fi
  log "discussion fetch attempt $attempt failed for $DISCUSSION_REPO"
  sleep 2
done
if [[ "$fetch_ok" -ne 1 ]]; then
  log "failed to fetch discussions for $DISCUSSION_REPO after retries"
  exit 0
fi

events="$(jq -c --arg repo "$DISCUSSION_REPO" --arg cursor "$cursor" --arg last_id "$last_id" '
  (
    .data.repository.discussions.nodes // []
  ) as $d
  | (
      [
        $d[]
        | {
            id,
            created_at: .createdAt,
            updated_at: .updatedAt,
            repo: $repo,
            discussion_number: .number,
            discussion_id: .id,
            discussion_url: .url,
            comment_id: null,
            reply_to_id: null,
            html_url: .url,
            author: (.author.login // "unknown"),
            body: (.body // ""),
            title: (.title // ""),
            kind: "discussion"
          }
      ]
      +
      [
        $d[]
        | . as $disc
        | ($disc.comments.nodes // [])[]
        | {
            id,
            created_at: .createdAt,
            updated_at: .updatedAt,
            repo: $repo,
            discussion_number: $disc.number,
            discussion_id: $disc.id,
            discussion_url: $disc.url,
            comment_id: .id,
            reply_to_id: .id,
            html_url: .url,
            author: (.author.login // "unknown"),
            body: (.body // ""),
            title: ($disc.title // ""),
            kind: "discussion_comment"
          }
      ]
      +
      [
        $d[]
        | . as $disc
        | ($disc.comments.nodes // [])[]
        | . as $comment
        | ($comment.replies.nodes // [])[]
        | {
            id,
            created_at: .createdAt,
            updated_at: .updatedAt,
            repo: $repo,
            discussion_number: $disc.number,
            discussion_id: $disc.id,
            discussion_url: $disc.url,
            comment_id: .id,
            reply_to_id: $comment.id,
            html_url: .url,
            author: (.author.login // "unknown"),
            body: (.body // ""),
            title: ($disc.title // ""),
            kind: "discussion_reply"
          }
      ]
    )
  | sort_by(.created_at, .id)
  | map(select((.created_at > $cursor) or (.created_at == $cursor and ((.id|tostring) > $last_id))))
' <<<"$gql_json")"

count="$(jq 'length' <<<"$events")"
if [[ "$count" -eq 0 ]]; then
  log "no unseen discussion events after cursor filtering"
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
  ev_disc_num="$(jq -r '.discussion_number' <<<"$ev")"
  ev_disc_id="$(jq -r '.discussion_id' <<<"$ev")"
  ev_comment_id="$(jq -r '.comment_id // ""' <<<"$ev")"
  ev_reply_to_id="$(jq -r '.reply_to_id // ""' <<<"$ev")"
  ev_author="$(jq -r '.author // "unknown"' <<<"$ev")"
  ev_body="$(jq -r '.body // ""' <<<"$ev")"
  ev_url="$(jq -r '.html_url' <<<"$ev")"
  ev_kind="$(jq -r '.kind' <<<"$ev")"
  ev_title="$(jq -r '.title // ""' <<<"$ev")"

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
    log "skip self-trigger event: repo=$ev_repo discussion=$ev_disc_num author=$ev_author id=$ev_id"
    continue
  fi

  if is_ignored_bot_author "$ev_author"; then
    log "skip bot-authored trigger: repo=$ev_repo discussion=$ev_disc_num author=$ev_author id=$ev_id"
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

  if [[ "$body_lc" == *"respond to all tagged threads"* ]]; then
    targets="$(jq -c --arg did "$ev_disc_id" --arg skip "$ev_id" --arg bot "$BOT_LOGIN" '
      .data.repository.discussions.nodes[]
      | select(.id == $did)
      | (
          [
            (.comments.nodes // [])[]
            | select(
                (.id != $skip)
                and ((.author.login // "unknown") != $bot)
                and (((.body // "") | ascii_downcase) | contains("@maintainer"))
                and (((.replies.nodes // []) | map(.author.login // "unknown") | index($bot)) == null)
              )
            | {
                source_id: .id,
                reply_to_id: .id,
                url: .url,
                author: (.author.login // "unknown"),
                body: (.body // ""),
                kind: "discussion_comment"
              }
          ]
          +
          [
            (.comments.nodes // [])[] as $c
            | ($c.replies.nodes // [])[]
            | select(
                (.id != $skip)
                and ((.author.login // "unknown") != $bot)
                and (((.body // "") | ascii_downcase) | contains("@maintainer"))
                and (((($c.replies.nodes // []) | map(.author.login // "unknown") | index($bot)) == null))
              )
            | {
                source_id: .id,
                reply_to_id: $c.id,
                url: .url,
                author: (.author.login // "unknown"),
                body: (.body // ""),
                kind: "discussion_reply"
              }
          ]
        )
      | unique_by(.id)
    ' <<<"$gql_json")"

    bulk_count=0
    while IFS= read -r target; do
      [[ -z "$target" ]] && continue
      tgt_id="$(jq -r '.source_id' <<<"$target")"
      tgt_reply_to_id="$(jq -r '.reply_to_id' <<<"$target")"
      tgt_url="$(jq -r '.url' <<<"$target")"
      tgt_author="$(jq -r '.author' <<<"$target")"
      tgt_body="$(jq -r '.body' <<<"$target")"
      tgt_kind="$(jq -r '.kind' <<<"$target")"

      target_prompt=$(cat <<PROMPT
You are an assistant responding in GitHub Discussions.
Repository: $ev_repo
Discussion: #$ev_disc_num
Discussion title: $ev_title
Target URL: $tgt_url
Target Author: @$tgt_author
Target Kind: $tgt_kind
Reason: The thread mentions the configured maintainer.

Target text:
$tgt_body

Instructions:
- Write a concise, technical, helpful response for this specific thread.
- Keep facts explicit; do not claim actions you did not perform.
PROMPT
)

      safe_repo="$(printf '%s' "$ev_repo" | sed 's#[^A-Za-z0-9_-]#-#g')"
      session_id="github-discussion-bulk-${safe_repo}-${ev_disc_num}"
      if ! target_json="$(run_agent_prompt "$session_id" "$target_prompt")"; then
        log "agent call failed for bulk target $tgt_id in discussion #$ev_disc_num"
        continue
      fi

      target_reply="$(jq -r '.result.payloads[0].text // empty' <<<"$target_json")"
      [[ -n "$target_reply" ]] || continue
      target_reply="${target_reply//@$FRIEND_LOGIN/$FRIEND_TAG}"
      if [[ "$target_reply" != *"$FRIEND_TAG"* ]]; then
        target_reply="${target_reply}"$'\n\n'"$FRIEND_TAG please help review."
      fi

      if [[ "$DRY_RUN" == "true" ]]; then
        log "dry-run: would reply to tagged thread target_id=$tgt_id"
      else
        if ! quota_can_reply; then
          log "reply limit reached during bulk run ($QUOTA_COUNT/$MAX_REPLIES_PER_24H); next slot at $QUOTA_WAKE_ISO"
          if [[ "$quota_alerted" -eq 0 ]]; then
            slack_notify "watcher rate limit reached: $QUOTA_COUNT/$MAX_REPLIES_PER_24H in rolling 24h. Next reply slot at $QUOTA_WAKE_ISO."
            quota_alerted=1
          fi
          break
        fi
        post_url=""
        mutation='mutation($discussionId:ID!, $replyToId:ID!, $body:String!) { addDiscussionComment(input:{discussionId:$discussionId, replyToId:$replyToId, body:$body}) { comment { id url } } }'
        post_resp="$($GH_BIN api graphql -f query="$mutation" -f discussionId="$ev_disc_id" -f replyToId="$tgt_reply_to_id" -f body="$target_reply" 2>/dev/null || true)"
        post_url="$(jq -r '.data.addDiscussionComment.comment.url // empty' <<<"$post_resp" 2>/dev/null || true)"
        if [[ -n "$post_url" ]]; then
          quota_record_reply
        fi
      fi
      bulk_count=$((bulk_count + 1))
      if [[ -n "${post_url:-}" ]]; then
        slack_notify "watcher replied to tagged discussion thread in $ev_repo #$ev_disc_num: $post_url (trigger: $tgt_url)"
      fi
    done < <(jq -c '.[]' <<<"$targets")

    summary="Processed bulk command request in $ev_repo discussion #$ev_disc_num: replied to $bulk_count tagged thread(s)."
    if [[ "$DRY_RUN" == "true" ]]; then
      log "dry-run: $summary"
      slack_notify "watcher dry-run: $summary ($ev_url)"
    else
      if quota_can_reply; then
        mutation='mutation($discussionId:ID!, $replyToId:ID!, $body:String!) { addDiscussionComment(input:{discussionId:$discussionId, replyToId:$replyToId, body:$body}) { comment { id url } } }'
        summary_resp="$($GH_BIN api graphql -f query="$mutation" -f discussionId="$ev_disc_id" -f replyToId="$ev_reply_to_id" -f body="$summary" 2>/dev/null || true)"
        summary_url="$(jq -r '.data.addDiscussionComment.comment.url // empty' <<<"$summary_resp" 2>/dev/null || true)"
        [[ -n "$summary_url" ]] && quota_record_reply
      fi
      slack_notify "watcher handled bulk /assistant request in $ev_repo discussion #$ev_disc_num: $bulk_count replies - $ev_url"
    fi

    processed=$((processed + 1))
    if [[ "$processed" -ge "$MAX_EVENTS" ]]; then
      log "reached MAX_EVENTS=$MAX_EVENTS; stopping early"
      break
    fi
    continue
  fi

  prompt=$(cat <<PROMPT
You are an assistant responding on GitHub Discussions.
Repository: $ev_repo
Discussion: #$ev_disc_num
Discussion title: $ev_title
Event URL: $ev_url
Event Author: @$ev_author
Event Kind: $ev_kind
Command Triggers: $COMMAND_TRIGGERS
Mention Triggers: $MENTION_TRIGGERS
Friend Mode: $FRIEND_MODE (friend @$FRIEND_LOGIN, tag $FRIEND_TAG)

Event text:
$ev_body

Instructions:
- Write a concise, technical, helpful reply for this discussion thread.
- Treat /collaborator as a collaboration handoff tag and coordinate directly with $FRIEND_TAG when present.
- If the user asks for action, include immediate next steps.
- Keep facts explicit; do not claim actions you did not perform.
PROMPT
)

  safe_repo="$(printf '%s' "$ev_repo" | sed 's#[^A-Za-z0-9_-]#-#g')"
  session_id="github-discussion-${safe_repo}-${ev_disc_num}"
  if ! agent_json="$(run_agent_prompt "$session_id" "$prompt")"; then
    log "agent call failed for $ev_repo discussion #$ev_disc_num event_id=$ev_id"
    continue
  fi

  reply="$(jq -r '.result.payloads[0].text // empty' <<<"$agent_json")"
  if [[ -z "$reply" ]]; then
    log "empty reply from agent for $ev_repo discussion #$ev_disc_num event_id=$ev_id"
    continue
  fi
  reply="${reply//@$FRIEND_LOGIN/$FRIEND_TAG}"
  if [[ "$reply" != *"$FRIEND_TAG"* ]]; then
    reply="${reply}"$'\n\n'"$FRIEND_TAG please help review."
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    log "dry-run: would reply to discussion #$ev_disc_num event_id=$ev_id"
    slack_notify "watcher dry-run: would reply on $ev_repo discussion #$ev_disc_num ($ev_url)"
  else
    post_url=""
    if [[ -n "$ev_reply_to_id" ]]; then
      mutation='mutation($discussionId:ID!, $replyToId:ID!, $body:String!) { addDiscussionComment(input:{discussionId:$discussionId, replyToId:$replyToId, body:$body}) { comment { id url } } }'
      post_resp="$($GH_BIN api graphql -f query="$mutation" -f discussionId="$ev_disc_id" -f replyToId="$ev_reply_to_id" -f body="$reply" 2>/dev/null || true)"
    else
      mutation='mutation($discussionId:ID!, $body:String!) { addDiscussionComment(input:{discussionId:$discussionId, body:$body}) { comment { id url } } }'
      post_resp="$($GH_BIN api graphql -f query="$mutation" -f discussionId="$ev_disc_id" -f body="$reply" 2>/dev/null || true)"
    fi
    post_url="$(jq -r '.data.addDiscussionComment.comment.url // empty' <<<"$post_resp" 2>/dev/null || true)"
    log "replied to $ev_repo discussion #$ev_disc_num event_id=$ev_id"
    if [[ -n "$post_url" ]]; then
      slack_notify "watcher replied in GitHub discussion $ev_repo #$ev_disc_num for @$ev_author: $post_url (trigger: $ev_url)"
    else
      slack_notify "watcher replied in GitHub discussion $ev_repo #$ev_disc_num for @$ev_author (trigger: $ev_url)"
    fi
    quota_record_reply
  fi

  processed=$((processed + 1))
  if [[ "$processed" -ge "$MAX_EVENTS" ]]; then
    log "reached MAX_EVENTS=$MAX_EVENTS; stopping early"
    break
  fi
done < <(jq -c '.[]' <<<"$events")

state_tmp="${STATE_FILE}.tmp"
jq -n --arg c "$current_cursor" --arg lid "$current_last_id" '{cursor:$c,last_id:$lid}' > "$state_tmp"
mv "$state_tmp" "$STATE_FILE"
chmod 600 "$STATE_FILE"

log "run complete: processed=$processed cursor=$current_cursor last_id=$current_last_id"
