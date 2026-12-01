#!/usr/bin/env bash
# Loki・Alloy・Alertmanager の設定を、マニフェストが指定する実イメージで検証する。Renovate の設定も検証する。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
CONFIG_DIR="$ROOT_DIR/manifests/platform/observability/config"
# renovate.json の customManagers が版を追う。
RENOVATE_IMAGE="ghcr.io/renovatebot/renovate:44.166.0"

workload_image() {
  sed -n 's/^ *image: *\([^ ]*\)$/\1/p' "$ROOT_DIR/manifests/platform/observability/$1.yaml" | head -n 1
}

docker run --rm -v "$CONFIG_DIR:/config:ro" "$(workload_image loki)" \
  -config.file=/config/loki.yaml -verify-config=true
docker run --rm -v "$CONFIG_DIR:/config:ro" "$(workload_image alloy)" \
  validate /config/config.alloy
alertmanager=(docker run --rm --entrypoint amtool -v "$CONFIG_DIR:/config:ro" "$(workload_image alertmanager)")
"${alertmanager[@]}" check-config /config/alertmanager.yaml
# 通知の経路: warning は朝のまとめ、critical は即時、Watchdog はデッドマンスイッチ。
for case in 'severity=warning slack-digest' 'severity=critical slack' 'alertname=Watchdog heartbeat' 'foo=bar discard'; do
  read -r labels want <<<"$case"
  "${alertmanager[@]}" config routes test --config.file=/config/alertmanager.yaml --verify.receivers="$want" "$labels" >/dev/null
done
docker run --rm --entrypoint renovate-config-validator -v "$ROOT_DIR:/repo:ro" "$RENOVATE_IMAGE" \
  --strict /repo/renovate.json /repo/.github/renovate/app.json
