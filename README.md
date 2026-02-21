# GitHub Comment Watcher (OpenClaw + Slack)

Sanitized template for running two GitHub watchers with OpenClaw-generated replies:
- `scripts/discussion-watcher.sh` for Discussions
- `scripts/repo-comment-watcher.sh` for Issues/PRs

Both watchers support:
- mention + slash-command triggers
- self-reply prevention
- rolling 24-hour reply quota (default: 20)
- Slack notifications (channel + optional DM fallback)
- collaborator handoff tag appended to replies

## What is Included
- `scripts/discussion-watcher.sh`
- `scripts/repo-comment-watcher.sh`
- `scripts/run-watchers.sh` (runs both)
- `config/*.env.example`
- `systemd/*.service` and `*.timer` templates

## Quick Start
1. Copy env templates:
```bash
cp config/discussion-watcher.env.example config/discussion-watcher.env
cp config/repo-comment-watcher.env.example config/repo-comment-watcher.env
```
2. Fill placeholders (`OWNER/REPO`, channel IDs, OpenClaw entry path).
3. Ensure required tools are installed: `gh`, `jq`, `node`, `curl`.
4. Verify GitHub auth for `gh` and Slack bot token availability.

## Trigger Policy
- `COMMAND_TRIGGERS` (default `/assistant`)
- `MENTION_TRIGGERS` (default `@assistant,@maintainer`)
- `ALLOW_SELF_TRIGGER=false` with `BOT_LOGINS` list to prevent loops

## Quota Policy
Global across both watchers via shared files:
- `QUOTA_STATE_FILE`
- `QUOTA_LOCK_FILE`

Default:
- `MAX_REPLIES_PER_24H=20`
- `QUOTA_WINDOW_SECONDS=86400`

When capped, watcher skips replies and sends a Slack message with next wake timestamp.

## systemd Setup
Copy templates to user systemd dir and adapt paths:
```bash
mkdir -p ~/.config/systemd/user
cp systemd/assistant-github-watcher.service ~/.config/systemd/user/
cp systemd/assistant-github-watcher.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now assistant-github-watcher.timer
```

## Security Notes
- Do not commit real tokens or private keys.
- Keep `.env` files out of git.
- Use app-scoped GitHub and Slack credentials with least privilege.
