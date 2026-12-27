#!/usr/bin/env bash
# talos-version.txt と kubernetes-version.txt の版にクラスタを揃える。
# ホストの k8s-auto-upgrade.timer から、日曜の昼のメンテナンスの時間に毎時実行する。
# PR のマージが承認の代わりで、ここでは安全に進められる場合だけ upgrade-safe を実行する。
#
# - 版が揃っている            : 何もしない
# - API に届かない            : 何もしない（次回に再判定）
# - 事前ゲートが通らない      : 版ごとに 1 回だけ通知して、次回に再判定
# - 版の後退 / minor の飛ばし / ノード間の版の混在 / 更新の失敗:
#   通知して停止フラグを立てる。人が確認して --clear-failure するまで何もしない
set -euo pipefail

UPGRADE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UPGRADE_AUTOMATION_DIR="$(cd "$UPGRADE_DIR/../.." && pwd)"

# shellcheck source=automation/scripts/common.sh
source "$UPGRADE_AUTOMATION_DIR/scripts/common.sh"
# shellcheck source=automation/scripts/upgrade/kubernetes-version.sh
source "$UPGRADE_DIR/kubernetes-version.sh"
# shellcheck source=automation/scripts/upgrade/talos-version.sh
source "$UPGRADE_DIR/talos-version.sh"

usage() {
  cat <<'USAGE'
Usage: auto-upgrade.sh [--dry-run | --clear-failure]

  (なし)           判定して、必要なら upgrade-safe を実行する
  --dry-run        判定だけ表示する（更新も通知もしない）
  --clear-failure  停止フラグを消す（原因を確かめてから使う）
USAGE
}

mode="run"
case "${1:-}" in
  "") ;;
  --dry-run) mode="dry-run" ;;
  --clear-failure) mode="clear" ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

state_dir="${K8S_AUTO_UPGRADE_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/k8s-auto-upgrade}"
failure_file="$state_dir/failed"
gate_notice_file="$state_dir/gate-blocked"
mkdir -p "$state_dir"

if [[ "$mode" == "clear" ]]; then
  rm -f "$failure_file" "$gate_notice_file"
  log_status "停止フラグを消しました。次回の timer から判定を再開します"
  exit 0
fi

# timer と手動実行が重ならないようにする
exec 9>"$state_dir/lock"
if ! flock -n 9; then
  log_warning "別の auto-upgrade が実行中です"
  exit 0
fi

webhook_url="$(get_config auto_upgrade slack_webhook_url "")"

json_escape() {
  local text="$1"
  text="${text//\\/\\\\}"
  text="${text//\"/\\\"}"
  text="${text//$'\n'/\\n}"
  printf '%s' "$text"
}

notify() {
  local message="[k8s-auto-upgrade] $1"
  log_status "通知: $1"
  [[ "$mode" == "run" && -n "$webhook_url" ]] || return 0
  curl -fsS -m 20 -X POST -H 'Content-Type: application/json' \
    --data "{\"text\":\"$(json_escape "$message")\"}" "$webhook_url" >/dev/null \
    || log_warning "Slack への通知に失敗しました"
}

# 人の確認が要る状態。以後の timer 実行は止まる。
stop_with_failure() {
  local reason="$1"
  if [[ "$mode" == "run" ]]; then
    printf '%s %s\n' "$(date -Is)" "$reason" >"$failure_file"
  fi
  notify "停止しました: ${reason}
確認後、ホストで \`automation/scripts/upgrade/auto-upgrade.sh --clear-failure\` を実行すると再開します"
  log_error "$reason"
  exit 1
}

if [[ -f "$failure_file" ]]; then
  log_warning "停止フラグがあるため何もしません: $(<"$failure_file")"
  log_warning "原因を確かめてから --clear-failure で解除します"
  exit 0
fi

desired_k8s="$(read_kubernetes_version)" || stop_with_failure "kubernetes-version.txt を読めません"
desired_talos="$(read_talos_version)" || stop_with_failure "talos-version.txt を読めません"
export KUBECONFIG="${KUBECONFIG:-$(kubeconfig_path)}"

# 接続できないのは一時的な障害とみなし、次回に再判定する（クラスタの停止は監視が通知する）
if ! version_json="$(cp_kubectl get --raw /version)"; then
  log_warning "control-plane の API に接続できません。次回に再判定します"
  exit 0
fi
server_version="$(sed -n 's/.*"gitVersion": *"\([^"]*\)".*/\1/p' <<<"$version_json")"
node_lines="$(cp_kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name} {.status.addresses[?(@.type=="InternalIP")].address} {.status.nodeInfo.kubeletVersion}{"\n"}{end}')"

if [[ ! "$server_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || [[ -z "$node_lines" ]]; then
  log_warning "クラスタの版を読めません（apiserver='${server_version}'）。次回に再判定します"
  exit 0
fi

log_status "目標: Talos ${desired_talos} / Kubernetes ${desired_k8s}（apiserver: ${server_version}）"

mixed_nodes="$(awk -v v="$server_version" '$3 != v { print $1 "=" $3 }' <<<"$node_lines")"
if [[ -n "$mixed_nodes" ]]; then
  stop_with_failure "apiserver (${server_version}) とノードの版が揃っていません: $(tr '\n' ' ' <<<"$mixed_nodes")"
fi

talos_lines=""
talos_mixed=""
while read -r node ip kubelet; do
  [[ -n "$node" ]] || continue
  talos_version="$(talos_node_version "$ip")"
  if [[ -z "$talos_version" ]]; then
    log_warning "ノード ${node} の Talos の版を読めません。次回に再判定します"
    exit 0
  fi
  talos_lines+="${node} ${ip} ${talos_version}"$'\n'
  if [[ "$talos_version" != "$(awk 'NR == 1 { print $3 }' <<<"$talos_lines")" ]]; then
    talos_mixed+="${node}=${talos_version} "
  fi
done <<<"$node_lines"
log_status "Talos の版: $(tr '\n' ' ' <<<"$talos_lines")"
if [[ -n "$talos_mixed" ]]; then
  stop_with_failure "ノード間で Talos の版が揃っていません: $(tr '\n' ' ' <<<"$talos_mixed")"
fi
current_talos="$(awk 'NR == 1 { print $3 }' <<<"$talos_lines")"

if [[ "$desired_k8s" == "$server_version" && "$desired_talos" == "$current_talos" ]]; then
  rm -f "$gate_notice_file"
  log_status "目標の版です。何もしません"
  exit 0
fi

if [[ "$desired_talos" != "$current_talos" ]]; then
  newest="$(printf '%s\n%s\n' "$desired_talos" "$current_talos" | sort -V | tail -n 1)"
  if [[ "$newest" != "$desired_talos" ]]; then
    stop_with_failure "目標 Talos ${desired_talos} が現在の ${current_talos} より古いです"
  fi
  current_minor="$(talos_minor "$current_talos")"
  desired_minor="$(talos_minor "$desired_talos")"
  if [[ "${current_minor%%.*}" != "${desired_minor%%.*}" ]] || (( ${desired_minor#*.} > ${current_minor#*.} + 1 )); then
    stop_with_failure "Talos ${current_talos} から ${desired_talos} へは minor を飛びます。1 つずつ上げてください"
  fi
fi

if [[ "$desired_k8s" != "$server_version" ]]; then
  newest="$(printf '%s\n%s\n' "$desired_k8s" "$server_version" | sort -V | tail -n 1)"
  if [[ "$newest" != "$desired_k8s" ]]; then
    stop_with_failure "目標 ${desired_k8s} が現在の ${server_version} より古いです"
  fi
  current_minor="$(kubernetes_minor "$server_version")"
  desired_minor="$(kubernetes_minor "$desired_k8s")"
  if [[ "${current_minor%%.*}" != "${desired_minor%%.*}" ]] || (( ${desired_minor#*.} > ${current_minor#*.} + 1 )); then
    stop_with_failure "${server_version} から ${desired_k8s} へは minor を飛ばします。1 つずつ上げてください"
  fi
fi

if [[ "$mode" == "dry-run" ]]; then
  log_status "[dry-run] Talos ${current_talos} -> ${desired_talos} / Kubernetes ${server_version} -> ${desired_k8s} の upgrade-safe を実行します"
  exit 0
fi

# 事前ゲートは一時的に落ちうる（Renovate の反映中など）。止めずに次回へ回し、通知は版ごとに 1 回
gate_key="${desired_talos} ${desired_k8s}"
if ! gate_output="$("$UPGRADE_AUTOMATION_DIR/scripts/cluster-check.sh" 2>&1)"; then
  printf '%s\n' "$gate_output"
  if [[ "$(cat "$gate_notice_file" 2>/dev/null)" != "$gate_key" ]]; then
    notify "Talos ${current_talos} -> ${desired_talos} / Kubernetes ${server_version} -> ${desired_k8s} を待っています。事前ゲートが通りません（通るまでメンテナンスの時間の毎時に再判定）
$(grep -E '^ *[^ ]+/[^ ]+ status=|sync=|NotReady' <<<"$gate_output" | head -n 10 || true)"
    printf '%s\n' "$gate_key" >"$gate_notice_file"
  fi
  exit 0
fi
rm -f "$gate_notice_file"

notify "Talos ${current_talos} -> ${desired_talos} / Kubernetes ${server_version} -> ${desired_k8s} を開始します。API サーバーと worker の Pod が一時的に止まります"
started_at="$(date +%s)"
run_log="${XDG_STATE_HOME:-$HOME/.local/state}/k8s-auto-upgrade/run.log"
if NON_INTERACTIVE=true K8S_RUN_LOG="$run_log" "$UPGRADE_AUTOMATION_DIR/scripts/run.sh" upgrade-safe; then
  elapsed=$(( ($(date +%s) - started_at) / 60 ))
  notify "Talos ${desired_talos} / Kubernetes ${desired_k8s} が完了しました（${elapsed} 分）。URL、Harbor の pull、DB を使うアプリを確かめてください"
else
  stop_with_failure "Talos ${desired_talos} / Kubernetes ${desired_k8s} の upgrade-safe が失敗しました。ログ: journalctl -u k8s-auto-upgrade、${run_log}"
fi
