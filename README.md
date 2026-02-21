# GitHub Comment Watcher (OpenClaw + Slack)

A production-style template for running an assistant that:
- monitors GitHub Discussions, Issues, and PR comments
- generates responses through OpenClaw
- posts replies back to GitHub
- posts activity notifications to Slack
- enforces safety controls (self-loop prevention + rolling reply quota)

This repository is intentionally sanitized and generic. No personal tokens, repo names, channel IDs, or bot identities are included.

## High-Level Behavior

The watcher runs as a scheduled job (typically via systemd timer).

Each cycle:
1. Fetches recent GitHub comment events.
2. Filters events by configured triggers (mentions and slash commands).
3. Skips self-authored events to prevent loops.
4. Applies a global rolling 24-hour reply quota (default 20 replies).
5. Calls OpenClaw to generate the response text.
6. Posts the response back to GitHub.
7. Sends a Slack notification with what happened and a link.

## OpenClaw Integration

The scripts do not implement LLM logic directly. They invoke OpenClaw agent runs for every candidate reply.

At runtime they call:
- `node "$OPENCLAW_ENTRY" --profile "$OPENCLAW_PROFILE" agent --session-id ... --message ... --json`

So OpenClaw is responsible for:
- model/provider routing
- prompt execution
- response generation

You control this through env vars:
- `OPENCLAW_ENTRY` (path to `openclaw.mjs`)
- `OPENCLAW_PROFILE` (profile to use)

## Included Components

- `scripts/discussion-watcher.sh`
  - scans GitHub Discussions comments/replies
- `scripts/repo-comment-watcher.sh`
  - scans Issues + PR issue comments + PR review comments
- `scripts/run-watchers.sh`
  - wrapper that runs both watchers per cycle
- `config/discussion-watcher.env.example`
- `config/repo-comment-watcher.env.example`
- `systemd/assistant-github-watcher.service`
- `systemd/assistant-github-watcher.timer`

## Triggering Rules

Configurable triggers:
- `COMMAND_TRIGGERS` (default: `/assistant`)
- `MENTION_TRIGGERS` (default: `@assistant,@maintainer`)

Loop prevention controls:
- `BOT_LOGIN`
- `BOT_LOGINS`
- `IGNORE_BOT_AUTHORS=true`
- `BOT_IGNORE_LOGINS`
- `ALLOW_SELF_TRIGGER=false`

If an event author matches bot identities, the watcher skips it.

## Quota and Rate Limiting

Global quota across both scripts:
- `MAX_REPLIES_PER_24H=20`
- `QUOTA_WINDOW_SECONDS=86400`

Shared state files:
- `QUOTA_STATE_FILE`
- `QUOTA_LOCK_FILE`

When quota is reached:
- GitHub reply is skipped
- Slack notification includes next wake-up time

## Slack Notifications

Slack is optional but recommended for operations visibility.

Primary target:
- `SLACK_NOTIFY_CHANNEL`

Optional fallback:
- `SLACK_NOTIFY_FALLBACK_USER` (DM if channel post fails, e.g. `not_in_channel`)

## Quick Start

1. Clone this repository.
2. Copy env templates:

```bash
cp config/discussion-watcher.env.example config/discussion-watcher.env
cp config/repo-comment-watcher.env.example config/repo-comment-watcher.env
```

3. Edit both env files:
- set `OWNER/REPO`
- set OpenClaw path/profile
- set Slack channel/user values
- tune trigger and quota policy

4. Ensure dependencies exist:
- `gh`
- `jq`
- `node`
- `curl`

5. Verify GitHub auth for `gh` and Slack bot token availability.

6. Dry-run first:

```bash
DRY_RUN=true scripts/discussion-watcher.sh
DRY_RUN=true scripts/repo-comment-watcher.sh
```

## systemd Deployment

Copy and adapt templates:

```bash
mkdir -p ~/.config/systemd/user
cp systemd/assistant-github-watcher.service ~/.config/systemd/user/
cp systemd/assistant-github-watcher.timer ~/.config/systemd/user/
```

Update service paths/env file paths for your host, then:

```bash
systemctl --user daemon-reload
systemctl --user enable --now assistant-github-watcher.timer
```

Check status:

```bash
systemctl --user status assistant-github-watcher.timer
systemctl --user status assistant-github-watcher.service
```

## Operational Notes

- Old cursors can cause backlog catch-up when first enabled.
- Use conservative trigger policy before broadening.
- Keep `MAX_EVENTS` bounded for predictable runtime.
- Keep bot identity list accurate to avoid reply loops.

## Security Notes

- Never commit real `.env` files.
- Do not commit tokens, private keys, or channel/user IDs.
- Use least-privilege GitHub and Slack credentials.
- Restrict write permissions to only what the bot needs.

## License

Add your preferred license before production use.
