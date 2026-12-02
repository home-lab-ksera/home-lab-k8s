#!/usr/bin/env bash
# クラスタを kubernetes-version.txt の版に上げる（kubeadm の手順）。前後の健全性ゲートは run.sh upgrade-safe が行う。
#   1. etcd の snapshot と kubeadm upgrade plan
#   2. control-plane: kubeadm → kubeadm upgrade apply → kubelet/kubectl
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

# ノードの APT を目標の minor に向け、指定したパッケージを目標の版で入れて固定する。
# 使い方: install_packages <IP> <package...>
install_packages() {
  local node_ssh=()
  k8s_ssh node_ssh "$1"
  shift
  "${node_ssh[@]}" "sudo bash -s -- ${target#v} $(kubernetes_minor "$target") $*" <<'REMOTE'
set -euo pipefail
version="$1" minor="$2"
shift 2
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${minor}/deb/ /" \
  >/etc/apt/sources.list.d/kubernetes.list
apt-get update -y
# apt の版は 1.36.0-1.1 のように後ろに番号が付く
package_version="$(apt-cache madison "$1" | awk -F'|' -v v="${version}-" '{gsub(/ /, "", $2)} index($2, v) == 1 {print $2; exit}')"
if [[ -z "$package_version" ]]; then
  echo "$1 ${version} が pkgs.k8s.io にありません" >&2
  exit 1
fi
packages=()
for package in "$@"; do packages+=("${package}=${package_version}"); done
# cri-tools（crictl）は kubeadm 1.36.6 から依存に含まれないので、明示して入れる（autoremove で消えないよう手動の扱いになる）
if [[ " $* " == *" kubeadm "* ]]; then packages+=(cri-tools); fi
apt-get install -y --allow-change-held-packages "${packages[@]}"
# unattended-upgrades や手作業の apt upgrade で版が動かないよう固定する
apt-mark hold "$@"
if [[ " $* " == *" kubelet "* ]]; then
  systemctl daemon-reload
  systemctl restart kubelet
fi
REMOTE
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
