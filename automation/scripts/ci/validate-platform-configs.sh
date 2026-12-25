#!/usr/bin/env bash
# Loki・Alloy・Alertmanager の設定を、マニフェストが指定する実イメージで検証する。Renovate の設定も検証する。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
CONFIG_DIR="$ROOT_DIR/manifests/platform/observability/config"
# renovate.json の customManagers が版を追う。
RENOVATE_IMAGE="ghcr.io/renovatebot/renovate:44.166.0"

# Alloy は自宅と OCI で共有（platform/observability/shared）、Loki と Alertmanager は OCI（oci/observability）のマニフェストにある。
workload_image() {
  local file
  for file in "$ROOT_DIR/manifests/platform/observability/$1.yaml" "$ROOT_DIR/manifests/oci/observability/$1.yaml" "$ROOT_DIR/manifests/platform/observability/shared/$1.yaml"; do
    [[ -f "$file" ]] && { sed -n 's/^ *image: *\([^ ]*\)$/\1/p' "$file" | head -n 1; return; }
  done
  echo "$1 のマニフェストがありません" >&2
  return 1
}

docker run --rm -v "$CONFIG_DIR:/config:ro" "$(workload_image loki)" \
  -config.file=/config/loki.yaml -verify-config=true
docker run --rm -v "$CONFIG_DIR:/config:ro" "$(workload_image alloy)" \
  validate /config/config.alloy
docker run --rm -v "$CONFIG_DIR:/config:ro" "$(workload_image alloy)" \
  validate /config/node-logs.alloy
# validate は部品を組み立てないため、stability.level の不足などは起動して初めて分かる。
# マニフェストと同じ stability.level で 10 秒起動し、組み立てのエラーで落とす。
# Kubernetes の discovery はクラスタの外では作れないので除く。
stability="$(sed -n 's/^ *- --stability\.level=\([a-z-]*\)$/\1/p' "$ROOT_DIR/manifests/platform/observability/shared/alloy.yaml")"
alloy_container="$(docker run --detach -v "$CONFIG_DIR:/config:ro" "$(workload_image alloy)" \
  run /config/config.alloy --storage.path=/tmp/alloy ${stability:+"--stability.level=$stability"})"
node_stability="$(sed -n 's/^ *- --stability\.level=\([a-z-]*\)$/\1/p' "$ROOT_DIR/manifests/platform/observability/node-logs.yaml")"
node_container="$(docker run --detach -e NODE_NAME=test-node -e CLUSTER_NAME=home-lab -e LOKI_URL=http://localhost:3100 \
  -v "$CONFIG_DIR:/config:ro" "$(workload_image alloy)" \
  run /config/node-logs.alloy --storage.path=/tmp/alloy ${node_stability:+"--stability.level=$node_stability"})"
sleep 10
alloy_log="$(docker logs "$alloy_container" 2>&1)"
node_log="$(docker logs "$node_container" 2>&1)"
docker rm --force "$alloy_container" "$node_container" >/dev/null
if grep 'failed to evaluate config' <<<"$alloy_log" | grep -v 'in-cluster configuration'; then
  echo 'Alloy の設定の組み立てに失敗しました' >&2
  exit 1
fi
if grep 'failed to evaluate config' <<<"$node_log"; then
  echo 'Alloy（ノードのログ）の設定の組み立てに失敗しました' >&2
  exit 1
fi
alertmanager=(docker run --rm --entrypoint amtool -v "$CONFIG_DIR:/config:ro" "$(workload_image alertmanager)")
"${alertmanager[@]}" check-config /config/alertmanager.yaml
# 通知の経路: warning は朝のまとめ、critical と失敗系（CronJobFailed・PodNotReady）は即時、Watchdog はデッドマンスイッチ。
# 最後の語が期待する receiver、それより前がラベル（amtool には 1 つずつ渡す）。
while read -r -a parts; do
  [[ ${#parts[@]} -ge 2 ]] || continue
  want="${parts[-1]}"
  labels=("${parts[@]:0:${#parts[@]}-1}")
  "${alertmanager[@]}" config routes test --config.file=/config/alertmanager.yaml --verify.receivers="$want" "${labels[@]}" >/dev/null
done <<'CASES'
severity=warning slack-digest
severity=critical slack
alertname=KubernetesCronJobFailed severity=warning slack
alertname=KubernetesPodNotReady severity=warning slack
alertname=Watchdog heartbeat
foo=bar discard
CASES
docker run --rm --entrypoint renovate-config-validator -v "$ROOT_DIR:/repo:ro" "$RENOVATE_IMAGE" \
  --strict /repo/renovate.json /repo/.github/renovate/app.json
