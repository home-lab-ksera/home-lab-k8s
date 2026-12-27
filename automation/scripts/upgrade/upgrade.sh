#!/usr/bin/env bash
# クラスタを talos-version.txt と kubernetes-version.txt の版に上げる（Talos の手順）。
# 前後の健全性ゲートは run.sh upgrade-safe が行う。
#   1. etcd の snapshot を取る
#   2. Talos の版が違えば、control-plane → worker の順に talosctl upgrade（drain と A/B ロールバックは Talos が行う）
#   3. Kubernetes の版が違えば talosctl upgrade-k8s（control-plane のコンポーネントと全ノードの kubelet）
#   4. apiserver と全ノードの kubelet が目標の版か確かめる
set -euo pipefail

UPGRADE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=automation/scripts/common.sh
source "$UPGRADE_DIR/../common.sh"
# shellcheck source=automation/scripts/upgrade/kubernetes-version.sh
source "$UPGRADE_DIR/kubernetes-version.sh"
# shellcheck source=automation/scripts/upgrade/talos-version.sh
source "$UPGRADE_DIR/talos-version.sh"

target_k8s="$(read_kubernetes_version)"
target_talos="$(read_talos_version)"
control_plane="$(control_plane_ip)"
export KUBECONFIG="${KUBECONFIG:-$(kubeconfig_path)}"

wait_for_api() {
  local deadline=$((SECONDS + 600))
  until cp_kubectl get --raw /readyz >/dev/null 2>&1; do
    if (( SECONDS >= deadline )); then
      log_error "Kubernetes API が 10 分たっても応答しません"
      return 1
    fi
    sleep 5
  done
}

wait_for_nodes_ready() {
  local deadline=$((SECONDS + 600)) nodes not_ready
  while :; do
    nodes="$(cp_kubectl get nodes --no-headers 2>/dev/null || true)"
    not_ready="$(awk '$2 != "Ready" { count++ } END { print count + 0 }' <<<"$nodes")"
    [[ -n "$nodes" && "$not_ready" == "0" ]] && return 0
    if (( SECONDS >= deadline )); then
      log_error "ノードが Ready に戻りません"
      cp_kubectl get nodes -o wide || true
      return 1
    fi
    sleep 5
  done
}

# ノード一覧（名前 IP）。Talos の更新は control-plane 以外を 1 台ずつ行う。
nodes="$(cp_kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name} {.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')"

current_talos="$(talos_node_version "$control_plane")"
server_version="$(cp_kubectl get --raw /version | sed -n 's/.*"gitVersion": *"\([^"]*\)".*/\1/p')"
if [[ "$current_talos" == "$target_talos" && "$server_version" == "$target_k8s" ]]; then
  log_status "Talos ${target_talos} / Kubernetes ${target_k8s} に揃っています。何もしません"
  exit 0
fi

log_status "=== 更新: Talos ${current_talos:-?} -> ${target_talos} / Kubernetes ${server_version:-?} -> ${target_k8s} ==="

log_status "etcd の snapshot を取得中..."
snapshot_dir="${XDG_STATE_HOME:-$HOME/.local/state}/k8s-auto-upgrade/etcd-snapshots"
mkdir -p "$snapshot_dir"
talosctl_cp --nodes "$control_plane" etcd snapshot "$snapshot_dir/etcd-snapshot-$(date +%Y%m%d-%H%M%S).db"
# 古い snapshot は最新 3 つだけ残す。
ls -1t "$snapshot_dir"/etcd-snapshot-*.db 2>/dev/null | tail -n +4 | xargs -r rm -f

if [[ "$current_talos" != "$target_talos" ]]; then
  log_status "Talos を更新中: control-plane (${control_plane})"
  talosctl_cp --nodes "$control_plane" upgrade --talos-version "$target_talos" --wait --timeout 30m
  wait_for_api
  while read -r node ip; do
    [[ -n "$node" && "$ip" != "$control_plane" ]] || continue
    log_status "Talos を更新中: ${node} (${ip})"
    talosctl_cp --nodes "$ip" upgrade --talos-version "$target_talos" --wait --timeout 30m
  done <<<"$nodes"
  wait_for_api
  wait_for_nodes_ready
fi

server_version="$(cp_kubectl get --raw /version | sed -n 's/.*"gitVersion": *"\([^"]*\)".*/\1/p')"
if [[ "$server_version" != "$target_k8s" ]]; then
  log_status "Kubernetes を更新中: ${server_version} -> ${target_k8s}"
  talosctl_cp --nodes "$control_plane" upgrade-k8s --to "$target_k8s"
  wait_for_api
fi

log_status "版を確認中..."
server_version="$(cp_kubectl get --raw /version | sed -n 's/.*"gitVersion": *"\([^"]*\)".*/\1/p')"
mismatched="$(cp_kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name} {.status.nodeInfo.kubeletVersion}{"\n"}{end}' | awk -v t="$target_k8s" '$2 != t')"
talos_mismatched=""
while read -r node ip; do
  [[ -n "$node" ]] || continue
  version="$(talos_node_version "$ip")"
  [[ "$version" == "$target_talos" ]] || talos_mismatched+="${node}=${version:-不明} "
done <<<"$nodes"
if [[ "$server_version" != "$target_k8s" || -n "$mismatched" || -n "$talos_mismatched" ]]; then
  log_error "目標の版に揃っていません: apiserver=${server_version:-不明} kubelet=${mismatched:-OK} talos=${talos_mismatched:-OK}"
  exit 1
fi
log_success "更新完了: Talos ${target_talos} / Kubernetes ${target_k8s}"
