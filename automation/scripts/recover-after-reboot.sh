#!/usr/bin/env bash
# ホストを再起動したあとに、止まっている k8s の VM を起動し、Kubernetes API と全ノードの Ready を待つ。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=automation/scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

VM_PREFIX="${K8S_VM_PREFIX:-k8s}"
MAX_WAIT_SECONDS="${RECOVER_MAX_WAIT_SECONDS:-300}"
CHECK_INTERVAL_SECONDS="${RECOVER_CHECK_INTERVAL_SECONDS:-10}"
export KUBECONFIG="${KUBECONFIG:-$(kubeconfig_path)}"

require_command() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    log_error "必要なコマンドが見つかりません: ${cmd}"
    exit 1
  fi
}

start_k8s_vms() {
  local vm_names
  # systemd から動くときは LANG=ja_JP.UTF-8 なので、domstate が「実行中」などと返る。C に固定する。
  vm_names="$(LC_ALL=C virsh list --all --name | awk -v prefix="${VM_PREFIX}-" 'index($0, prefix) == 1 { print }')"

  if [[ -z "$vm_names" ]]; then
    log_error "${VM_PREFIX}- で始まる VM が見つかりません"
    exit 1
  fi

  log_status "k8s VM を起動します"
  while IFS= read -r vm_name; do
    [[ -z "$vm_name" ]] && continue
    local state
    state="$(LC_ALL=C virsh domstate "$vm_name" | tr -d '[:space:]')"
    if [[ "$state" == "running" ]]; then
      log_status "すでに起動済み: ${vm_name}"
      continue
    fi
    # libvirt の autostart が同時に起動することがある（再起動の直後は libvirtd の起動と重なる）。
    # start が失敗しても、その時点で running なら起動済みとして扱う。
    if ! virsh start "$vm_name" >/dev/null; then
      state="$(LC_ALL=C virsh domstate "$vm_name" | tr -d '[:space:]')"
      if [[ "$state" != "running" ]]; then
        log_error "起動できません: ${vm_name}（状態: ${state}）"
        exit 1
      fi
      log_status "autostart で起動済み: ${vm_name}"
      continue
    fi
    log_status "起動: ${vm_name}"
  done <<< "$vm_names"
}

wait_for_api_ready() {
  local deadline
  deadline=$((SECONDS + MAX_WAIT_SECONDS))

  log_status "Kubernetes API 応答待ち (${MAX_WAIT_SECONDS}秒まで)"
  until cp_kubectl get nodes >/dev/null 2>&1; do
    if (( SECONDS >= deadline )); then
      log_error "タイムアウト: Kubernetes API に接続できません"
      return 1
    fi
    sleep "$CHECK_INTERVAL_SECONDS"
  done
  log_success "Kubernetes API への接続を確認しました"
}

wait_for_nodes_ready() {
  local deadline
  deadline=$((SECONDS + MAX_WAIT_SECONDS))

  log_status "全ノード Ready 待ち (${MAX_WAIT_SECONDS}秒まで)"
  while true; do
    local nodes not_ready_count total_count
    nodes="$(cp_kubectl get nodes --no-headers 2>/dev/null || true)"
    not_ready_count="$(awk '$2 !~ /^Ready/ { count++ } END { print count + 0 }' <<<"$nodes")"
    total_count="$(awk 'NF { count++ } END { print count + 0 }' <<<"$nodes")"

    if [[ "$total_count" -gt 0 && "$not_ready_count" -eq 0 ]]; then
      log_success "全ノード Ready: ${total_count}"
      return 0
    fi

    if (( SECONDS >= deadline )); then
      log_warning "ノードが Ready になりきっていません（未Ready: ${not_ready_count}/${total_count}）"
      cp_kubectl get nodes -o wide || true
      return 1
    fi
    sleep "$CHECK_INTERVAL_SECONDS"
  done
}

print_post_status() {
  log_status "VM 状態"
  LC_ALL=C virsh list --all

  log_status "ノード状態"
  cp_kubectl get nodes -o wide

  log_status "主要 Pod 状態（Running/Completed 以外）"
  kubectl get pods -A --no-headers 2>/dev/null | awk '$4 != "Running" && $4 != "Completed" { print $1, $2, $4 }' || true
}

main() {
  require_command virsh
  require_command kubectl

  log_status "=== ホスト再起動後の k8s 復旧開始 ==="
  start_k8s_vms

  if ! wait_for_api_ready; then
    print_post_status
    exit 1
  fi

  wait_for_nodes_ready || true
  print_post_status
  log_success "=== 復旧処理を完了しました ==="
}

main "$@"
