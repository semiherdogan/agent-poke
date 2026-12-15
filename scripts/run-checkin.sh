#!/usr/bin/env bash
set -uo pipefail

LOG_DIR="/app/logs"
LOG_KEEP="${LOG_KEEP:-20}"
DRIVER="/app/lib/drive-agent.expect"
mkdir -p "$LOG_DIR"

export PATH="/usr/local/bin:/usr/bin:/bin:${PATH:-}"
export HOME="${HOME:-/home/agent}"

STAMP="$(date +%Y%m%d-%H%M%S)"
LOG="$LOG_DIR/run-$STAMP.log"
TMP_DIR="$LOG_DIR/.run-$STAMP"
mkdir -p "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT

find "$LOG_DIR" -name 'run-*.log' -type f -printf '%T@ %p\n' 2>/dev/null \
    | sort -rn \
    | awk -v keep="$LOG_KEEP" 'NR > keep {print $2}' \
    | xargs -r rm -f 2>/dev/null || true

if [ "$#" -gt 0 ]; then
    AGENTS=("$@")
else
    read -r -a AGENTS <<< "${AGENTS:-codex claude}"
fi

run_agent() {
    local name="$1" rc

    case "$name" in
        codex)
            if ! command -v codex >/dev/null 2>&1; then
                echo "[skip] codex not on PATH"
                return 127
            fi
            local login_out
            login_out=$(timeout -k 5 15 codex login status </dev/null 2>&1)
            rc=$?
            if [ "$rc" -ne 0 ]; then
                local timeout_rc=124 killed_rc=137
                if [ "$rc" -eq "$timeout_rc" ] || [ "$rc" -eq "$killed_rc" ]; then
                    echo "[fail] codex login status timed out (exit=$rc)"
                else
                    echo "[fail] codex login check failed (login status exit=$rc)"
                fi
                [ -n "$login_out" ] && echo "$login_out"
                return "$rc"
            fi
            echo "[ok] codex login status: $(printf '%s' "$login_out" | tr '\n' ' ')"
            expect "$DRIVER" codex "${CHECKIN_PROMPT:-Hey!}"
            rc=$?
            if [ "$rc" -ne 0 ]; then
                echo "[fail] codex exit=$rc"
                return "$rc"
            fi
            ;;
        claude)
            if ! command -v claude >/dev/null 2>&1; then
                echo "[skip] claude not on PATH"
                return 127
            fi
            local output rc
            output="$(timeout -k 10 "${CLAUDE_TIMEOUT_SECS:-90}" claude -p "${CHECKIN_PROMPT:-Hey!}" --output-format json --max-turns 1 </dev/null)"
            rc=$?
            if [ "$rc" -eq 0 ] && jq -e '.type == "result" and .is_error == false and (.result | type == "string" and length > 0)' >/dev/null 2>&1 <<< "$output"; then
                jq -r '"[ok] claude session=\(.session_id // "?") duration_ms=\(.duration_ms // "?")", .result' <<< "$output"
            else
                echo "[fail] claude exit=$rc"
                printf '%s\n' "$output"
                if [ "$rc" -ne 0 ]; then
                    return "$rc"
                fi
                return 1
            fi
            ;;
        ollama)
            if [ -z "${OLLAMA_API_KEY:-}" ]; then
                echo "[skip] ollama missing OLLAMA_API_KEY"
                return 127
            fi
            local body
            body="$(curl -fsS --max-time "${OLLAMA_TIMEOUT_SECS:-90}" https://ollama.com/api/chat \
                -H "Authorization: Bearer $OLLAMA_API_KEY" \
                -H "Content-Type: application/json" \
                -d "$(jq -n \
                    --arg model "${OLLAMA_MODEL:-gpt-oss:120b}" \
                    --arg content "${CHECKIN_PROMPT:-Hey!}" \
                    '{model: $model, messages: [{role: "user", content: $content}], stream: false}')")"
            rc=$?
            if [ "$rc" -eq 0 ] && jq -e 'type == "object" and (has("error") | not) and .done == true and (.message.content | type == "string" and length > 0)' >/dev/null 2>&1 <<< "$body"; then
                jq -r '"[ok] ollama model=\(.model) done=\(.done)", .message.content' <<< "$body"
            else
                echo "[fail] ollama exit=$rc"
                printf '%s\n' "$body"
                if [ "$rc" -ne 0 ]; then
                    return "$rc"
                fi
                return 1
            fi
            ;;
        *)
            echo "[skip] unsupported agent '$name'"
            return 2
            ;;
    esac
    echo
}

notify_failure() {
    local text clean entry name curl_err curl_rc token

    if [ -z "${TELEGRAM_NOTIFY_URL:-}" ]; then
        echo "[skip] telegram not configured"
        return 0
    fi

    text="agent-poke: check-in failed on $(hostname)"
    for entry in "$@"; do
        text+=$'\n'"${entry%%:*} exit=${entry#*:}"
    done
    for entry in "$@"; do
        name="${entry%%:*}"
        text+=$'\n\n'"--- $name ---"$'\n'"$(tail -c 600 "$TMP_DIR/$name.log" 2>/dev/null)"
    done
    text+=$'\n\n'"$(date '+%Y-%m-%d %H:%M:%S')"
    text="${text:0:3500}"

    # Byte-based cuts in the C locale can split a UTF-8 character; Telegram rejects invalid UTF-8.
    clean="$(printf '%s' "$text" | iconv -f UTF-8 -t UTF-8 -c 2>/dev/null)"
    if [ -n "$clean" ]; then
        text="$clean"
    fi

    # Capture stderr so the URL and its embedded bot token can be redacted if curl echoes them.
    curl_err="$(curl -fsS --max-time 15 -o /dev/null "$TELEGRAM_NOTIFY_URL" \
        --data-urlencode "text=${text}" 2>&1)"
    curl_rc=$?
    if [ "$curl_rc" -eq 0 ]; then
        echo "[ok] telegram notification sent"
    else
        echo "[warn] telegram notification failed (curl exit=$curl_rc)"
        if [ -n "$curl_err" ]; then
            # curl may print only part of the URL, so redact the token on its own too.
            token=""
            if [[ "$TELEGRAM_NOTIFY_URL" == *"/bot"* ]]; then
                token="${TELEGRAM_NOTIFY_URL#*/bot}"
                token="${token%%/*}"
            fi
            curl_err="${curl_err//"$TELEGRAM_NOTIFY_URL"/<redacted>}"
            if [ -n "$token" ]; then
                curl_err="${curl_err//"$token"/<redacted>}"
            fi
            echo "$curl_err"
        fi
    fi
    return 0
}

{
    echo "agent-poke run @ $(date)"
    echo "cwd: $(pwd)"
    echo "home: $HOME"
    echo "agents: ${AGENTS[*]}"
    echo

    cd /workspace
    status=0
    pids=()
    names=()
    failed=()

    for agent in "${AGENTS[@]}"; do
        (
            run_agent "$agent"
        ) >"$TMP_DIR/$agent.log" 2>&1 &

        pid="$!"
        pids+=("$pid")
        names+=("$agent")
        echo "[start] $agent pid=$pid"
    done

    for index in "${!pids[@]}"; do
        agent="${names[$index]}"
        pid="${pids[$index]}"

        wait "$pid"
        rc=$?
        if [ "$rc" -eq 0 ]; then
            echo "[ok] $agent"
        else
            echo "[warn] $agent check-in exited non-zero (exit=$rc)"
            failed+=("$agent:$rc")
            status=1
        fi

        if grep -q '[^[:space:]]' "$TMP_DIR/$agent.log"; then
            echo
            echo "=== $(date '+%Y-%m-%d %H:%M:%S') :: $agent ==="
            cat "$TMP_DIR/$agent.log"
        fi
    done

    if [ "${#failed[@]}" -gt 0 ]; then
        notify_failure "${failed[@]}"
    fi

    echo "=== done @ $(date '+%Y-%m-%d %H:%M:%S') ==="
    exit "$status"
} >>"$LOG" 2>&1
