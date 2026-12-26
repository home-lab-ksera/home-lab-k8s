#!/usr/bin/env bash
# ホストの再起動が要るとき（unattended-upgrades が /var/run/reboot-required を置いたとき）に、決めた時間に再起動する。
# ホストの k8s-auto-reboot.timer から root で実行する。設置は automation/host-setup/install-host-auto.sh。
# スクリプトは root 所有の clone（/opt/home-lab-k8s-auto）にあり、timer のたびに sync-host-auto.sh が main に合わせる。
#
#   auto-reboot.sh             再起動が要り、止めてよい状態なら、通知して再起動する
#   auto-reboot.sh --dry-run   判定だけ表示する（通知も再起動もしない）
#   auto-reboot.sh --after-boot 起動のあとに 1 回だけ実行する。復旧を待って結果を通知する
#
# 見送る条件: Kubernetes の自動更新が動いている、API に届かない、CronJob の Job が待っても終わらない。
# 日曜の 13:30・15:30・17:30 に再判定する。見送りの通知は、同じ再起動待ちの間は最初の 1 回だけ送る。
# それでも再起動できなければ HostRebootRequired（7 日）が知らせる。
set -euo pipefail

RUN_USER="${RUN_USER:-ksera}"
SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
REPO_DIR="${REPO_DIR:-$(cd "$SCRIPT_DIR/../../.." && pwd)}"
# shellcheck source=automation/scripts/common.sh
source "$REPO_DIR/automation/scripts/common.sh"
# 通知先は auto-upgrade と同じ settings.toml（[auto_upgrade] slack_webhook_url）。
SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_URL:-$(get_config auto_upgrade slack_webhook_url "")}"
REBOOT_REQUIRED_FILE="${REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"
STATE_DIR="${K8S_AUTO_REBOOT_STATE_DIR:-/var/lib/k8s-auto-reboot}"
JOB_WAIT_SECONDS="${JOB_WAIT_SECONDS:-3600}"
JOB_CHECK_INTERVAL_SECONDS="${JOB_CHECK_INTERVAL_SECONDS:-300}"
RECOVER_WAIT_SECONDS="${RECOVER_WAIT_SECONDS:-900}"
export KUBECONFIG="${KUBECONFIG:-/home/${RUN_USER}/.kube/config}"
marker="$STATE_DIR/rebooted-at"
skip_marker="$STATE_DIR/skip-notified"

mode="run"
case "${1:-}" in
  "") ;;
  --dry-run) mode="dry-run" ;;
  --after-boot) mode="after-boot" ;;
  *) echo "Usage: auto-reboot.sh [--dry-run | --after-boot]" >&2; exit 2 ;;
esac

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

json_escape() {
  local text="$1"
  text="${text//\\/\\\\}"
  text="${text//\"/\\\"}"
  text="${text//$'\n'/\\n}"
  printf '%s' "$text"
}

notify() {
  log "通知: $1"
  [[ "$mode" != "dry-run" && -n "$SLACK_WEBHOOK_URL" ]] || return 0
  curl -fsS -m 20 -X POST -H 'Content-Type: application/json' \
    --data "{\"text\":\"$(json_escape "[k8s-auto-reboot] $1")\"}" "$SLACK_WEBHOOK_URL" >/dev/null \
    || log "Slack への通知に失敗しました"
}

skip_fingerprint() {
  { cat "$REBOOT_REQUIRED_FILE" 2>/dev/null || true; cat "${REBOOT_REQUIRED_FILE}.pkgs" 2>/dev/null || true; } | tr '\n' ' '
}

# 同じ再起動待ちの間は、見送りの通知を 1 回だけ送る。
notify_skip() {
  local message="$1" current
  current="$(skip_fingerprint)"
  if [[ -f "$skip_marker" ]] && [[ "$(cat "$skip_marker" 2>/dev/null || true)" == "$current" ]]; then
    log "見送りの通知は送信済みです: $message"
    return 0
  fi
  if [[ "$mode" != "dry-run" ]]; then
    mkdir -p "$STATE_DIR"
    printf '%s' "$current" >"$skip_marker"
  fi
  notify "$message"
}

# 中断するとやり直しや二重の通知が起きる、CronJob の Job だけを待つ。単独の Job（再試行を続けるものなど）は待たない。
active_cronjob_jobs() {
  kubectl get jobs -A --no-headers \
    -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,ACTIVE:.status.active,OWNER:.metadata.ownerReferences[0].kind' \
    | awk '$3 ~ /^[1-9]/ && $4 == "CronJob" { print $1 "/" $2 }'
}

after_boot() {
  local started problems=() automatic=0
  started="$(cat "$marker" 2>/dev/null || true)"
  [[ -n "$started" ]] && automatic=1
  rm -f "$marker" "$skip_marker"
  log "起動のあとの確認を始めます（再起動の開始: ${started:-不明}）"
  if ! runuser -u "$RUN_USER" -- env HOME="/home/${RUN_USER}" KUBECONFIG="$KUBECONFIG" \
      RECOVER_MAX_WAIT_SECONDS="$RECOVER_WAIT_SECONDS" "$REPO_DIR/automation/scripts/recover-after-reboot.sh"; then
    problems+=("recover-after-reboot.sh が失敗しました")
  fi
  if ! /usr/sbin/exportfs -v 2>/dev/null | grep -q '/mnt/k8s-storage'; then
    problems+=("NFS が export されていません（sudo /usr/sbin/exportfs -v）")
  fi
  local deadline=$((SECONDS + RECOVER_WAIT_SECONDS)) unhealthy="" not_ready=""
  while true; do
    not_ready="$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 != "Ready" { print $1 }' || true)"
    unhealthy="$(kubectl -n argocd get applications --no-headers \
      -o custom-columns='NAME:.metadata.name,HEALTH:.status.health.status' 2>/dev/null \
      | awk '$2 != "Healthy" { print $1 }' || echo '（取得できない）')"
    [[ -n "$not_ready$unhealthy" ]] || break
    (( SECONDS < deadline )) || break
    sleep 30
  done
  [[ -z "$not_ready" ]] || problems+=("Ready でない Node: $(tr '\n' ' ' <<<"$not_ready")")
  [[ -z "$unhealthy" ]] || problems+=("Healthy でない Application: $(tr '\n' ' ' <<<"$unhealthy")")
  if ((${#problems[@]})); then
    notify "起動のあと、戻っていないものがあります:
$(printf -- '- %s\n' "${problems[@]}")手順: docs/operations.md の「ホストを再起動したあと」"
    return 1
  fi
  if (( automatic )); then
    notify "再起動のあと、Node と全 Application が戻りました"
  else
    log "起動のあとの確認が完了しました（手動の起動なので成功は通知しません）"
  fi
}

if [[ "$mode" == "after-boot" ]]; then
  after_boot
  exit $?
fi

if [[ ! -f "$REBOOT_REQUIRED_FILE" ]]; then
  rm -f "$skip_marker"
  log "再起動は要りません"
  exit 0
fi
packages="$(sort -u "${REBOOT_REQUIRED_FILE}.pkgs" 2>/dev/null | tr '\n' ' ' || true)"
log "再起動が要ります（${packages:-パッケージ不明}）"

if systemctl is-active --quiet k8s-auto-upgrade.service; then
  notify_skip "Kubernetes の自動更新が動いているため、再起動を見送りました。次の timer で再判定します"
  exit 0
fi
if ! kubectl get nodes >/dev/null 2>&1; then
  notify_skip "Kubernetes の API に届かないため、再起動を見送りました。クラスタの状態を確かめてください"
  exit 1
fi

deadline=$((SECONDS + JOB_WAIT_SECONDS))
while true; do
  if ! jobs="$(active_cronjob_jobs)"; then
    notify_skip "Job の一覧を取れないため、再起動を見送りました。クラスタの状態を確かめてください"
    exit 1
  fi
  [[ -n "$jobs" ]] || break
  if (( SECONDS >= deadline )); then
    notify_skip "CronJob の Job が終わらないため、再起動を見送りました: $(tr '\n' ' ' <<<"$jobs")"
    exit 0
  fi
  log "Job の終了を待ちます: $(tr '\n' ' ' <<<"$jobs")"
  [[ "$mode" == "dry-run" ]] && exit 0
  sleep "$JOB_CHECK_INTERVAL_SECONDS"
done

if [[ "$mode" == "dry-run" ]]; then
  log "[dry-run] ホストを再起動します"
  exit 0
fi

mkdir -p "$STATE_DIR"
date -Is >"$marker"
notify "ホストを再起動します（${packages:-パッケージ不明}）。数分、クラスタ全体が止まります"
systemctl reboot
