#!/usr/bin/env bash
# クラスタの健全性を確かめる: 全ノードが Ready、異常な Pod がない、ArgoCD の Application が全部 Synced/Healthy。
# annotation health-gate: allow-progressing の Application は Progressing も通す（終わらない Job など）。
# 失敗して終わった Job の Pod（phase Failed）は数えない。失敗は KubernetesCronJobFailed のアラートが知らせる。
# make verify、upgrade-safe の前後、containerd の更新後に使う。問題があれば一覧を出して 1 で終わる。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=automation/scripts/common.sh
source "$SCRIPT_DIR/common.sh"

problems=""
add_problems() {
  local title="$1" lines="$2"
  [[ -z "$lines" ]] || problems+="${title}:"$'\n'"${lines}"$'\n'
}

log_status "クラスタの健全性を確認中..."

# 取得の失敗（SSH や API の停止）は set -e でそのまま失敗にする
nodes="$(cp_kubectl get nodes --no-headers)"
pods="$(cp_kubectl get pods -A --no-headers)"
failed_job_pods="$(cp_kubectl "get pods -A --no-headers --field-selector=status.phase=Failed -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,OWNER:.metadata.ownerReferences[0].kind")"
apps="$(cp_kubectl "get applications -n argocd --no-headers -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,GATE:.metadata.annotations.health-gate")"

add_problems "Ready でないノード" "$(awk '$2 != "Ready" {print "  " $1 " " $2}' <<<"$nodes")"
add_problems "異常な Pod" "$(awk 'NR == FNR { if ($3 == "Job") done[$1 "/" $2] = 1; next } ($1 "/" $2) in done { next } $4 ~ /(CrashLoopBackOff|ImagePullBackOff|ErrImagePull|Error|CreateContainerConfigError|RunContainerError)/ {print "  " $1 "/" $2 " status=" $4}' <(printf '%s\n' "$failed_job_pods") <(printf '%s\n' "$pods"))"
if [[ -z "$apps" ]]; then
  add_problems "ArgoCD" "  Application が 1 つもありません"
else
  add_problems "Synced/Healthy でない Application" "$(awk '$2 != "Synced" || ($3 != "Healthy" && !($3 == "Progressing" && $4 == "allow-progressing")) {print "  " $1 " sync=" $2 " health=" $3}' <<<"$apps")"
fi

if [[ -n "$problems" ]]; then
  printf '%s' "$problems" >&2
  log_error "クラスタの健全性の確認に失敗しました"
  exit 1
fi
log_success "全ノード Ready、異常な Pod なし、Application $(awk 'END {print NR}' <<<"$apps") 個が Synced/Healthy"
