# agent-poke project notes

## Purpose

`agent-poke` runs small scheduled check-ins against supported AI CLIs/services so their usage window is opened by a real user-style message.

Current supported agents:

- `codex`
- `claude`
- `ollama` via Ollama Cloud

## How it works

The scheduler is a Docker service. `supercronic` reads `config/schedule.cron` and runs `/app/scripts/run-checkin.sh`.

The production schedule is provider-specific. `config/schedule.cron` is the source of truth for active times and commented examples.

`run-checkin.sh`:

- reads enabled agents from the `AGENTS` environment variable, defaulting to `codex claude`
- ignores `AGENTS` when explicit agent names are passed, as the cron schedule does
- starts enabled agents in parallel
- writes logs to `logs/run-*.log`
- keeps only the newest `LOG_KEEP` run logs
- sends one Telegram message when at least one agent check-in exits non-zero (see Failure notifications)

For Codex, `run-checkin.sh` first runs `codex login status` and fails the check-in when it reports not logged in. Then `lib/drive-agent.expect` launches the interactive CLI with `CHECKIN_PROMPT`, waits for output to settle, then exits the process.

For Claude, `run-checkin.sh` runs `claude -p` with `--output-format json --max-turns 1` under `timeout` (`CLAUDE_TIMEOUT_SECS`, default 90). The check-in fails unless the JSON result has `is_error: false` and a non-empty `result`.

For Ollama Cloud, `run-checkin.sh` uses `curl` to send `CHECKIN_PROMPT` to `https://ollama.com/api/chat` with `stream: false`.

This is intentional. The check-in should be a real model request, not just a dry command or health check. If a provider's 5-hour usage window starts when a real prompt/message is sent, this path is meant to trigger that window.

## Important limit assumption

The code can only guarantee that it sends a real prompt through the provider path. It cannot independently prove provider-side window accounting.

When adding a new provider, verify that:

- the configured command/API call sends an actual model request
- the request consumes normal usage for that provider
- the provider starts or refreshes the intended usage window on that request

For Ollama Cloud specifically, using `OLLAMA_API_KEY` is acceptable as long as it stays in `.env`, Compose environment, or another local secret source and is never committed.

## Main files

- `Dockerfile`: installs runtime dependencies and AI CLIs.
- `docker-compose.yml`: service config, environment, volumes, enabled agents.
- `config/schedule.cron`: scheduled check-in times.
- `scripts/entrypoint.sh`: dispatches `schedule`, `checkin`, and login commands.
- `scripts/run-checkin.sh`: agent selection, parallel execution, log retention.
- `lib/drive-agent.expect`: interactive CLI driver for Codex.
- `scripts/login-codex.sh`: Codex login wrapper.
- `scripts/login-claude.sh`: Claude login wrapper.
- `logs/`: runtime logs, ignored except `.gitkeep`.
- `workspace/`: mounted working directory used by the agents.

## Enable or disable agents

Use `AGENTS` in `docker-compose.yml`.

Examples:

```yaml
AGENTS: codex claude
AGENTS: codex
AGENTS: claude
AGENTS: codex claude ollama
AGENTS: ollama
```

Manual runs can target one or more agents:

```sh
docker compose run --rm agent-poke checkin codex
docker compose run --rm agent-poke checkin claude
docker compose run --rm agent-poke checkin codex claude
docker compose run --rm agent-poke checkin ollama
```

## Ollama Cloud

Ollama Cloud uses direct API access. Put secrets in `.env`, not in git:

```sh
OLLAMA_API_KEY=your_api_key
OLLAMA_MODEL=gpt-oss:120b
```

`docker-compose.yml` passes those values into the container. `OLLAMA_MODEL` defaults to `gpt-oss:120b`.

If `ollama` is enabled but `OLLAMA_API_KEY` is missing, the runner logs:

```text
[skip] ollama missing OLLAMA_API_KEY
```

The first verification should be a manual check-in with logs confirming a real response from Ollama:

```sh
docker compose run --rm agent-poke checkin ollama
```

## Failure notifications

The runner can send a Telegram message when a check-in fails. It uses one variable holding the full Bot API sendMessage URL, including the chat id. The URL embeds the bot token, so keep it in `.env` and never commit it:

```sh
TELEGRAM_NOTIFY_URL=https://api.telegram.org/botYOUR_BOT_TOKEN/sendMessage?chat_id=@your_channel
```

A message is sent only when an agent's check-in exits non-zero, and it never changes the run's exit status. If the variable is unset or empty, the runner logs:

```text
[skip] telegram not configured
```

Test the path with an unsupported agent name, which exits non-zero without contacting any provider:

```sh
docker compose run --rm agent-poke checkin bogus
```

Notified: any agent that exits non-zero. That covers Claude check-in failures, a failed Ollama API request, Ollama enabled without `OLLAMA_API_KEY`, Codex not logged in, a Codex driver that exits non-zero, a missing CLI binary, and an unsupported agent name.

Not notified (known limitation): a Codex login that expired or was revoked on the server side can still pass, because `codex login status` only reads local credentials, and the interactive driver does not verify that a real model response arrived.

## Local workflow rules

- Keep changes narrow.
- Prefer project-provided commands.
- For behavior changes, run the narrowest relevant check first.
