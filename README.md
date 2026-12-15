# agent-poke

Runs Codex, Claude Code, and optional Ollama Cloud check-ins at fixed times with a tiny scheduled message.

The container does not automate Codex or Claude account login. The user logs in once through each official CLI flow, and credentials stay in the persistent Docker home volume. Ollama Cloud uses `OLLAMA_API_KEY` from the local environment.

## Schedule

The schedule is static and provider-specific. See `config/schedule.cron` for active times and commented examples.

The timezone is configured with `TZ` in `docker-compose.yml`. The default is:

```yaml
TZ: Europe/Istanbul
```

Change times in `config/schedule.cron` if needed.

## Quick Start

```sh
git clone https://github.com/semiherdogan/agent-poke.git
cd agent-poke
docker compose build
```

Log in once:

```sh
docker compose run --rm agent-poke login-codex
docker compose run --rm agent-poke login-claude
```

Run a manual check:

```sh
docker compose run --rm agent-poke checkin
```

This verifies that saved login state works inside the container. It also lets you answer any first-run Codex workspace trust prompt before the scheduled runs start.

Start the scheduler:

```sh
docker compose up -d
```

## Server Deployment

On a server with Docker installed, clone the repository and prepare writable runtime directories:

```sh
git clone https://github.com/semiherdogan/agent-poke.git
cd agent-poke
mkdir -p logs workspace
chown -R 1001:1001 logs workspace
```

Then follow the login and scheduler steps above.

If you already cloned the repository, update and rebuild with:

```sh
git pull
docker compose up -d --build
```

## Login

Codex and Claude login must be done by the user. Ollama Cloud uses `OLLAMA_API_KEY`.

Codex uses the device auth flow:

```sh
docker compose run --rm agent-poke login-codex
```

This runs:

```sh
codex login --device-auth
```

Open the URL shown by Codex, enter the device code, finish login, then return to the terminal.

Claude Code uses its official auth command with the Claude.ai subscription flow:

```sh
docker compose run --rm agent-poke login-claude
```

This runs:

```sh
claude auth login --claudeai
```

Finish the browser login flow when Claude prompts for it.

Both logins are stored in the `agent_home` Docker volume mounted at `/home/agent`.

Do not run `docker compose down -v` unless you want to delete the saved login state.

## Manual Check

Run both agents:

```sh
docker compose run --rm agent-poke checkin
```

Run one agent:

```sh
docker compose run --rm agent-poke checkin codex
docker compose run --rm agent-poke checkin claude
docker compose run --rm agent-poke checkin ollama
```

Codex check-ins use an interactive CLI flow:

- run `codex login status` and fail the check-in if Codex is not logged in
- start the interactive CLI with `CHECKIN_PROMPT` as the initial prompt
- wait for output to settle
- exit the CLI

Claude check-ins run `claude -p` with `--output-format json --max-turns 1`. The runner fails the check-in unless the JSON result has `is_error: false` and a non-empty `result`. The call is limited by `CLAUDE_TIMEOUT_SECS` (default 90).

Ollama Cloud sends `CHECKIN_PROMPT` to the chat API with `OLLAMA_API_KEY`.

Agents are started in parallel during the same scheduled run, so a slow response from one CLI does not delay the other.

Override the message with `CHECKIN_PROMPT` in `docker-compose.yml`.

## Failure Notifications

The runner can send a Telegram message when a check-in fails. It uses one variable holding the full Bot API sendMessage URL, including the chat id. The URL embeds the bot token, so keep it in `.env` and never commit it:

```sh
TELEGRAM_NOTIFY_URL=https://api.telegram.org/botYOUR_BOT_TOKEN/sendMessage?chat_id=@your_channel
```

A message is sent only when an agent's check-in exits non-zero. If the variable is unset or empty, the runner logs `[skip] telegram not configured`.

Test the path with an unsupported agent name, which exits non-zero without contacting any provider:

```sh
docker compose run --rm agent-poke checkin bogus
```

Notified: any agent that exits non-zero. That covers Claude check-in failures, a failed Ollama API request, Ollama enabled without `OLLAMA_API_KEY`, Codex not logged in, a Codex driver that exits non-zero, a missing CLI binary, and an unsupported agent name.

Not notified (known limitation): a Codex login that expired or was revoked on the server side can still pass, because `codex login status` only reads local credentials, and the interactive driver does not verify that a real model response arrived.

## Trust and Usage Notes

After login, run one manual check so Codex can ask and remember any workspace trust prompt, and to confirm Claude returns a real response:

```sh
docker compose run --rm agent-poke checkin
```

Scheduled Codex runs use the interactive path. That keeps its behavior aligned with normal CLI usage instead of using programmatic modes like `codex exec`. Claude uses `claude -p` so the result can be verified.

These check-ins make real model requests and count as usage for their respective CLIs.

## Run Scheduler

Start the scheduler:

```sh
docker compose up -d
```

Check status:

```sh
docker compose ps
```

Stop the service without deleting login state:

```sh
docker compose down
```

## Logs

Check-in logs are written to:

```sh
logs/run-*.log
```

View recent logs:

```sh
ls -lt logs
tail -n 120 logs/run-*.log
```

The runner keeps the most recent `run-*.log` files based on `LOG_KEEP` in `docker-compose.yml`. The default is:

```yaml
LOG_KEEP: 20
```

Scheduler logs are visible with:

```sh
docker compose logs -f agent-poke
```

Raw Codex TUI output is hidden by default because it contains terminal escape sequences. To debug raw Codex output (`RAW_AGENT_OUTPUT` applies to Codex only), set:

```yaml
RAW_AGENT_OUTPUT: 1
```

Default logs only record start, success, and failure status for each agent.

## Server Permission Fix

If you see `Permission denied` for `/app/logs/run-*.log`, fix host directory ownership:

```sh
mkdir -p logs workspace
chown -R 1001:1001 logs workspace
```

The container user is `agent` with UID/GID `1001:1001`.
Depending on your server setup, the `chown` command may need `sudo`.

## Server Notes

- Keep the `agent_home` volume. Removing it removes CLI login state.
- Keep `/workspace` stable. If Codex asks to trust the working directory, approve it once during manual login or manual check. Claude check-ins use print mode, which skips the trust dialog.
- Do not bake credentials into the image.
- After changing scripts or Dockerfile, run `docker compose up -d --build`.

## Roadmap

- Optional session transcript summaries: read the latest local Codex and Claude JSONL session files and extract the final assistant reply for cleaner logs. This should stay opt-in because session transcripts may contain prompts, tool output, and file content. TUI output parsing is intentionally avoided.
- Healthcheck command for validating login state, writable logs, workspace trust, and CLI availability before enabling the scheduler.

## License

MIT
