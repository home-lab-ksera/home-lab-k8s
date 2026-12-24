#!/bin/bash
# OCI の AMD Micro（k3s の外）で動く見張り番。k3s が落ちても動くよう、監視と通知を k3s に依存させない。
# systemd timer から 1 分ごとに呼ばれる。状態は /var/lib/oci-watchdog に保存し、変化時だけ Slack に送る。
set -euo pipefail

CONF="${WATCHDOG_CONF:-/etc/oci-watchdog/watchdog.env}"
STATE_DIR="${WATCHDOG_STATE_DIR:-/var/lib/oci-watchdog}"
FAIL_THRESHOLD="${WATCHDOG_FAIL_THRESHOLD:-3}"
REPEAT_SECONDS="${WATCHDOG_REPEAT_SECONDS:-14400}"
CURL_TIMEOUT="${WATCHDOG_TIMEOUT:-8}"
TARGETS=(oci-k3s-api oci-k3s-1-ssh oci-k3s-2-ssh blog-public argocd-webhook)

# shellcheck source=/dev/null
source "$CONF"
: "${SLACK_WEBHOOK_URL:?SLACK_WEBHOOK_URL が設定されていません}"

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

log() { printf '%s %s\n' "$(date -Is)" "$*"; }

tcp_check() {
  local host=$1 port=$2
  timeout "$CURL_TIMEOUT" bash -c "exec 3<>/dev/tcp/$host/$port" 2>/dev/null
}

check_target() {
  local name=$1 code
  case "$name" in
    oci-k3s-api)
      code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time "$CURL_TIMEOUT" https://10.20.1.86:6443/livez) || return 1
      [[ "$code" == 401 || "$code" == 200 ]]
      ;;
    oci-k3s-1-ssh)
      tcp_check 10.20.1.86 22
      ;;
    oci-k3s-2-ssh)
      tcp_check 10.20.1.202 22
      ;;
    blog-public)
      code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time "$CURL_TIMEOUT" https://blog.qroksera.com/) || return 1
      [[ "$code" == 200 ]]
      ;;
    argocd-webhook)
      code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time "$CURL_TIMEOUT" -X POST \
        -H 'Content-Type: application/json' --data '{}' https://argocd-webhook.qroksera.com/api/webhook) || return 1
      [[ "$code" == 400 || "$code" == 401 || "$code" == 403 ]]
      ;;
    *)
      log "unknown target: $name"
      return 1
      ;;
  esac
}

send_slack() {
  local text=$1
  curl -fsS --max-time "$CURL_TIMEOUT" -X POST -H 'Content-Type: application/json' \
    --data "{\"text\":\"${text}\"}" "$SLACK_WEBHOOK_URL" >/dev/null
}

new_down=()
resolved=()

for name in "${TARGETS[@]}"; do
  fail_file="$STATE_DIR/$name.fail"
  alerted_file="$STATE_DIR/$name.alerted"
  last_file="$STATE_DIR/$name.last"
  fail_count=$(cat "$fail_file" 2>/dev/null || echo 0)
  if check_target "$name"; then
    if [[ -f "$alerted_file" ]]; then
      resolved+=("$name")
    fi
    printf '0\n' > "$fail_file"
  else
    fail_count=$((fail_count + 1))
    printf '%s\n' "$fail_count" > "$fail_file"
    if (( fail_count >= FAIL_THRESHOLD )); then
      now=$(date +%s)
      last=$(cat "$last_file" 2>/dev/null || echo 0)
      if [[ ! -f "$alerted_file" ]] || (( now - last >= REPEAT_SECONDS )); then
        new_down+=("$name")
      fi
    fi
  fi
done

messages=()
if (( ${#new_down[@]} > 0 )); then
  messages+=("[CRITICAL] OCI 外の見張り番: ${new_down[*]} が応答しません")
fi
if (( ${#resolved[@]} > 0 )); then
  messages+=("[RESOLVED] OCI 外の見張り番: ${resolved[*]} が復旧しました")
fi
if (( ${#messages[@]} == 0 )); then
  exit 0
fi

send_ok=1
for message in "${messages[@]}"; do
  if ! send_slack "$message"; then
    log "Slack への送信に失敗しました: $message"
    send_ok=0
  fi
done
if (( send_ok == 0 )); then
  exit 1
fi

now=$(date +%s)
for name in "${new_down[@]}"; do
  printf '1\n' > "$STATE_DIR/$name.alerted"
  printf '%s\n' "$now" > "$STATE_DIR/$name.last"
done
for name in "${resolved[@]}"; do
  rm -f "$STATE_DIR/$name.alerted" "$STATE_DIR/$name.last"
done
