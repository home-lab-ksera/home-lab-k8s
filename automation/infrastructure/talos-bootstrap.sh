#!/usr/bin/env bash
# Phase 2 の後半: Talos の VM を待ち、etcd を bootstrap し、Cilium を入れてノードを Ready にする。
# machine config と talosconfig は clean-and-deploy.sh が .talos/ に生成している。
# 成功すると ~/.talos/config（TALOSCONFIG）と ~/.kube/config（KUBECONFIG）を更新する。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
TALOS_DIR="$SCRIPT_DIR/.talos"
TALOSCTL="${TALOSCTL:-talosctl}"
HELM_VERSION="v3.19.0"
cd "$SCRIPT_DIR"
# shellcheck source=automation/scripts/common.sh
source "$SCRIPT_DIR/../scripts/common.sh"

TALOSCONFIG_TARGET="$(talosconfig_path)"
KUBECONFIG_TARGET="$(kubeconfig_path)"
export TALOSCONFIG="$TALOSCONFIG_TARGET"
export KUBECONFIG="$KUBECONFIG_TARGET"

control_plane="$(terraform output -raw control_plane_ip)"
mapfile -t worker_ips < <(terraform output -json worker_ips | jq -r '.[]')
node_ips=("$control_plane" "${worker_ips[@]}")

wait_for_talos() {
  local ip="$1" deadline=$((SECONDS + 600))
  log_status "Talos API の応答待ち: ${ip}"
  until "$TALOSCTL" --talosconfig "$TALOS_DIR/talosconfig" --endpoints "$ip" --nodes "$ip" version --short >/dev/null 2>&1; do
    if (( SECONDS >= deadline )); then
      log_error "Talos API が 10 分たっても応答しません: ${ip}"
      return 1
    fi
    sleep 5
  done
}

"$TALOSCTL" --talosconfig "$TALOS_DIR/talosconfig" config endpoint "$control_plane" >/dev/null
mkdir -p "$(dirname "$TALOSCONFIG_TARGET")"
install -m 0600 "$TALOS_DIR/talosconfig" "$TALOSCONFIG_TARGET"

for ip in "${node_ips[@]}"; do
  wait_for_talos "$ip"
done

log_status "etcd を bootstrap 中: ${control_plane}"
if ! bootstrap_output="$("$TALOSCTL" --talosconfig "$TALOSCONFIG_TARGET" --endpoints "$control_plane" --nodes "$control_plane" bootstrap 2>&1)"; then
  if grep -qi 'already' <<<"$bootstrap_output"; then
    log_warning "すでに bootstrap 済みです"
  else
    printf '%s\n' "$bootstrap_output" >&2
    log_error "etcd の bootstrap に失敗しました"
    exit 1
  fi
fi

mkdir -p "$(dirname "$KUBECONFIG_TARGET")"
if [[ -f "$KUBECONFIG_TARGET" ]]; then
  cp "$KUBECONFIG_TARGET" "${KUBECONFIG_TARGET}.bak-$(date +%Y%m%d_%H%M%S)"
fi
log_status "Kubernetes API と kubeconfig の準備待ち"
deadline=$((SECONDS + 600))
until "$TALOSCTL" --talosconfig "$TALOSCONFIG_TARGET" --endpoints "$control_plane" --nodes "$control_plane" kubeconfig "$KUBECONFIG_TARGET" --force --merge=false >/dev/null 2>&1 \
  && kubectl get --raw /readyz >/dev/null 2>&1; do
  if (( SECONDS >= deadline )); then
    log_error "Kubernetes API が 10 分たっても応答しません"
    exit 1
  fi
  sleep 5
done

# この label があると MetalLB は control-plane から LoadBalancer IP を広告しない。
kubectl label node k8s-control-plane node.kubernetes.io/exclude-from-external-load-balancers- >/dev/null 2>&1 || true

log_status "Cilium を導入中..."
cilium_version="$(awk '/chart: cilium/ { found = 1 } found && /targetRevision:/ { print $2; exit }' "$ROOT_DIR/manifests/bootstrap/applications/infrastructure/cilium.yaml")"
if [[ ! "$cilium_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  log_error "Cilium の版を取得できません: $ROOT_DIR/manifests/bootstrap/applications/infrastructure/cilium.yaml"
  exit 1
fi
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
helm_archive="helm-${HELM_VERSION}-linux-amd64.tar.gz"
curl -fsSL -o "$tmp_dir/$helm_archive" "https://get.helm.sh/${helm_archive}"
curl -fsSL -o "$tmp_dir/${helm_archive}.sha256sum" "https://get.helm.sh/${helm_archive}.sha256sum"
(cd "$tmp_dir" && sha256sum -c "${helm_archive}.sha256sum" >/dev/null)
tar -xzf "$tmp_dir/$helm_archive" -C "$tmp_dir" linux-amd64/helm
"$tmp_dir/linux-amd64/helm" template cilium cilium --repo https://helm.cilium.io --version "$cilium_version" \
  --namespace kube-system -f "$ROOT_DIR/manifests/infrastructure/networking/cilium/values.yaml" >"$tmp_dir/cilium.yaml"
kubectl apply --server-side -f "$tmp_dir/cilium.yaml"
kubectl -n kube-system rollout status daemonset/cilium --timeout=600s
kubectl -n kube-system rollout status deployment/cilium-operator --timeout=300s

expected_nodes=$((1 + ${#worker_ips[@]}))
log_status "全 ${expected_nodes} ノードの Ready 待ち"
deadline=$((SECONDS + 600))
while :; do
  ready="$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready" { count++ } END { print count + 0 }')"
  (( ready >= expected_nodes )) && break
  if (( SECONDS >= deadline )); then
    log_error "ノードが Ready になりません（Ready: ${ready}/${expected_nodes}）"
    kubectl get nodes -o wide || true
    exit 1
  fi
  sleep 5
done
log_success "Talos クラスタと Cilium の準備ができました"
