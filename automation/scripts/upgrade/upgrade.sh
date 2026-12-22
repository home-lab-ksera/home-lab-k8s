#!/usr/bin/env bash
# クラスタを kubernetes-version.txt の版に上げる（kubeadm の手順）。前後の健全性ゲートは run.sh upgrade-safe が行う。
#   1. etcd の snapshot と kubeadm upgrade plan
#   2. control-plane: kubeadm → kubeadm upgrade apply → kubelet/kubectl → API の応答を待つ
#   3. worker を 1 台ずつ: drain → kubeadm → kubeadm upgrade node → kubelet/kubectl → uncordon
#   4. apiserver と全ノードの kubelet が目標の版か確かめる
set -euo pipefail

UPGRADE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=automation/scripts/common.sh
source "$UPGRADE_DIR/../common.sh"
# shellcheck source=automation/scripts/upgrade/kubernetes-version.sh
source "$UPGRADE_DIR/kubernetes-version.sh"

target="$(read_kubernetes_version)"
control_plane="$(control_plane_ip)"
cp_ssh=()
k8s_ssh cp_ssh "$control_plane"

# ノードで node-packages.sh を実行する。使い方: install_packages <IP> <package...>
install_packages() {
  local node_ssh=()
  k8s_ssh node_ssh "$1"
  shift
  "${node_ssh[@]}" "sudo bash -s -- ${target#v} $(kubernetes_minor "$target") $*" <"$UPGRADE_DIR/node-packages.sh"
}

# control-plane の kubelet を入れ替えると、API サーバーの static Pod も作り直されて数十秒応答しない。
# 次の kubectl の前に、/readyz が通るまで待つ（5 分まで）。
wait_for_api() {
  local deadline=$((SECONDS + 300))
  until cp_kubectl get --raw /readyz >/dev/null 2>&1; do
    if (( SECONDS >= deadline )); then
      log_error "Kubernetes API が 5 分たっても応答しません"
      return 1
    fi
    sleep 5
  done
}

log_status "=== Kubernetes upgrade: ${target} ==="

log_status "etcd の snapshot を取得中..."
"${cp_ssh[@]}" "sudo KUBECONFIG=/etc/kubernetes/admin.conf bash -s" <<'REMOTE'
set -euo pipefail
pod="$(kubectl -n kube-system get pods -l component=etcd -o jsonpath='{.items[0].metadata.name}')"
kubectl -n kube-system exec "$pod" -- etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save "/var/lib/etcd/etcd-snapshot-$(date +%Y%m%d-%H%M%S).db"
REMOTE

log_status "control-plane を更新中..."
install_packages "$control_plane" kubeadm
"${cp_ssh[@]}" "sudo kubeadm upgrade plan ${target}"
"${cp_ssh[@]}" "sudo kubeadm upgrade apply ${target} -y"
install_packages "$control_plane" kubelet kubectl
log_status "kubelet の再起動後、API サーバーの応答を待っています..."
wait_for_api

# kubeadm upgrade apply は /etc/kubernetes/tmp に etcd のバックアップを残す（1 回 0.5〜2.5GB）。
# 古いものはディスクを埋めるので、最新の 1 つだけ残して消す。
"${cp_ssh[@]}" "sudo bash -c 'ls -1dt /etc/kubernetes/tmp/kubeadm-backup-etcd-* 2>/dev/null | tail -n +2 | xargs -r rm -rf'"

# worker は control-plane のラベルがないノード。IP はノードの InternalIP を使う。
workers="$(cp_kubectl "get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{range .items[*]}{.metadata.name} {.status.addresses[?(@.type==\"InternalIP\")].address}{\"\\n\"}{end}'")"
# ssh が標準入力を読むので、一覧は fd 3 から読む
while read -r -u 3 node ip; do
  [[ -n "$node" ]] || continue
  log_status "worker を更新中: ${node} (${ip})"
  cp_kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=10m
  install_packages "$ip" kubeadm
  worker_ssh=()
  k8s_ssh worker_ssh "$ip"
  "${worker_ssh[@]}" "sudo kubeadm upgrade node"
  install_packages "$ip" kubelet kubectl
  cp_kubectl uncordon "$node"
done 3<<<"$workers"

log_status "版を確認中..."
server_version="$(cp_kubectl get --raw /version | sed -n 's/.*"gitVersion": *"\([^"]*\)".*/\1/p')"
mismatched="$(cp_kubectl "get nodes -o jsonpath='{range .items[*]}{.metadata.name} {.status.nodeInfo.kubeletVersion}{\"\\n\"}{end}'" | awk -v t="$target" '$2 != t')"
if [[ "$server_version" != "$target" || -n "$mismatched" ]]; then
  log_error "目標の版 ${target} に揃っていません: apiserver=${server_version:-不明}"
  [[ -z "$mismatched" ]] || printf '%s\n' "$mismatched" >&2
  exit 1
fi
log_success "Kubernetes upgrade 完了: ${target}"
