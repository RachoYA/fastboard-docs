#!/usr/bin/env bash
# Сторож: проверяет, что бот жив и канал к модели на месте.
# Запускается таймером раз в 5 минут (deploy/system/fastboard-watchdog.timer).
#
# Failures go to the journal. Telegram goes to ALERT_CHAT_ID, or ADMIN_CHAT_ID
# if that is empty, and the same failure is sent at most once an hour.
# If LLM_BACKEND=vllm and vLLM answers, Ollama and the GPU tunnel are log-only.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
STATE_DIR="$ROOT/state"
LAST_ALERT="$STATE_DIR/watchdog-last-alert"
ALERT_COOLDOWN=3600

# Token, chat ids, and model endpoints. The python scripts read the rest.
if [ -f .env ]; then
    TELEGRAM_BOT_TOKEN=$(grep -E '^TELEGRAM_BOT_TOKEN=' .env | cut -d= -f2- | tr -d '"')
    ADMIN_CHAT_ID=$(grep -E '^ADMIN_CHAT_ID=' .env | cut -d= -f2- | tr -d '"' || true)
    OLLAMA_URL=$(grep -E '^OLLAMA_URL=' .env | cut -d= -f2- | tr -d '"' || true)
    LLM_BACKEND=$(grep -E '^LLM_BACKEND=' .env | cut -d= -f2- | tr -d '"' || true)
    VLLM_BASE_URL=$(grep -E '^VLLM_BASE_URL=' .env | cut -d= -f2- | tr -d '"' || true)
    VLLM_MODEL=$(grep -E '^VLLM_MODEL=' .env | cut -d= -f2- | tr -d '"' || true)
    VLLM_API_KEY=$(grep -E '^VLLM_API_KEY=' .env | cut -d= -f2- | tr -d '"' || true)
    ALERT_CHAT_ID=$(grep -E '^ALERT_CHAT_ID=' .env | cut -d= -f2- | tr -d '"' || true)
    WATCHDOG_TELEGRAM=$(grep -E '^WATCHDOG_TELEGRAM=' .env | cut -d= -f2- | tr -d '"' || true)
    WATCHDOG_REQUIRE_OLLAMA=$(grep -E '^WATCHDOG_REQUIRE_OLLAMA=' .env | cut -d= -f2- | tr -d '"' || true)
fi
ALERT_CHAT_ID="${ALERT_CHAT_ID:-${ADMIN_CHAT_ID:-}}"
WATCHDOG_TELEGRAM="${WATCHDOG_TELEGRAM:-1}"
WATCHDOG_REQUIRE_OLLAMA="${WATCHDOG_REQUIRE_OLLAMA:-}"
OLLAMA_URL="${OLLAMA_URL:-http://127.0.0.1:11434}"
LLM_BACKEND="${LLM_BACKEND:-ollama}"
VLLM_BASE_URL="${VLLM_BASE_URL:-http://127.0.0.1:8000/v1}"
VLLM_BASE_URL="${VLLM_BASE_URL%/}"
VLLM_MODEL="${VLLM_MODEL:-}"

# Какой systemd спрашивать: службы системные (deploy/system/), для запуска
# с пользовательскими юнитами задайте SYSTEMCTL="systemctl --user".
SYSTEMCTL="${SYSTEMCTL:-systemctl}"

problems=()
notes=()
vllm_ok=0

$SYSTEMCTL is-active --quiet fastboard-bot.service \
    || problems+=("бот не запущен (fastboard-bot.service)")

if [ "$LLM_BACKEND" = "vllm" ]; then
    if [ -z "$VLLM_MODEL" ]; then
        problems+=("VLLM_MODEL не задан")
    else
        vllm_payload=$(printf '{"model":"%s","messages":[{"role":"user","content":"ping"}],"max_tokens":1}' "$VLLM_MODEL")
        if [ -n "${VLLM_API_KEY:-}" ]; then
            curl -fsS -m 20 -H "Authorization: Bearer $VLLM_API_KEY" \
                -H "Content-Type: application/json" --data "$vllm_payload" \
                "$VLLM_BASE_URL/chat/completions" >/dev/null 2>&1 \
                && vllm_ok=1 \
                || problems+=("vLLM недоступен: $VLLM_BASE_URL")
        else
            curl -fsS -m 20 -H "Content-Type: application/json" --data "$vllm_payload" \
                "$VLLM_BASE_URL/chat/completions" >/dev/null 2>&1 \
                && vllm_ok=1 \
                || problems+=("vLLM недоступен: $VLLM_BASE_URL")
        fi
    fi
fi

# Embeddings and images still go through Ollama. While vLLM is answering,
# a dead tunnel is journal-only. WATCHDOG_REQUIRE_OLLAMA=1 sends Telegram too.
require_ollama=1
if [ "$LLM_BACKEND" = "vllm" ] && [ "$vllm_ok" = "1" ] && [ "${WATCHDOG_REQUIRE_OLLAMA}" != "1" ]; then
    require_ollama=0
fi
if ! $SYSTEMCTL is-active --quiet gpu-ollama-tunnel.service; then
    if [ "$require_ollama" = "1" ]; then
        problems+=("туннель к GPU не поднят (gpu-ollama-tunnel.service)")
    else
        notes+=("туннель к GPU не поднят")
    fi
fi
if ! curl -fsS -m 15 "$OLLAMA_URL/api/version" >/dev/null 2>&1; then
    if [ "$require_ollama" = "1" ]; then
        problems+=("модель недоступна: $OLLAMA_URL не отвечает")
    else
        notes+=("Ollama недоступен: $OLLAMA_URL")
    fi
fi

# Веб-API Фиби проверяем, только если его служба включена на этом сервере
if $SYSTEMCTL is-enabled --quiet fastboard-web.service 2>/dev/null; then
    curl -fsS -m 10 http://127.0.0.1:8080/health >/dev/null 2>&1 \
        || problems+=("веб-API Фиби не отвечает (fastboard-web.service)")
fi

# Туннель, который часто переподключается, формально «active», но связь рвётся
restarts=$($SYSTEMCTL show gpu-ollama-tunnel.service -p NRestarts --value 2>/dev/null || echo 0)
prev_restarts=$(cat "$STATE_DIR/watchdog-restarts" 2>/dev/null || true)
# Пустой файл остаётся, если запись не удалась (например, на полном диске):
# без этой проверки следующий запуск сравнил бы весь счётчик с нулём
[[ "$prev_restarts" =~ ^[0-9]+$ ]] || prev_restarts=$restarts
if [ "$restarts" -gt $((prev_restarts + 3)) ]; then
    if [ "$require_ollama" = "1" ]; then
        problems+=("туннель переподключался $((restarts - prev_restarts)) раз с прошлой проверки")
    else
        notes+=("туннель переподключался $((restarts - prev_restarts)) раз")
    fi
fi
mkdir -p "$STATE_DIR"
echo "$restarts" > "$STATE_DIR/watchdog-restarts"

# Диск: база и логи растут, а места на сервере немного
free_pct=$(df --output=pcent "$ROOT" | tail -1 | tr -dc '0-9')
[ "${free_pct:-0}" -lt 92 ] || problems+=("диск заполнен на ${free_pct}%")

if [ ${#notes[@]} -gt 0 ]; then
    echo "$(date -u +%FT%TZ) log only: $(printf '%s; ' "${notes[@]}")" >&2
fi

if [ ${#problems[@]} -eq 0 ]; then
    echo "$(date -u +%FT%TZ) всё в порядке: бот и модель чата на месте"
    exit 0
fi

message="⚠️ Консультант Fastboard: $(printf '%s; ' "${problems[@]}")"
echo "$(date -u +%FT%TZ) $message" >&2

now=$(date +%s)
last=$(cat "$LAST_ALERT" 2>/dev/null || echo 0)
if [ "${WATCHDOG_TELEGRAM}" = "1" ] && [ -n "${ALERT_CHAT_ID:-}" ] \
    && [ $((now - last)) -ge "$ALERT_COOLDOWN" ]; then
    curl -sS -m 20 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        -d "chat_id=${ALERT_CHAT_ID}" --data-urlencode "text=${message}" >/dev/null \
        && echo "$now" > "$LAST_ALERT"
fi
exit 1
