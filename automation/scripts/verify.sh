#!/usr/bin/env bash
# Phase 5: control-plane の admin.conf を手元の kubeconfig に写し、ArgoCD を再読込させてからクラスタの健全性を確かめる。
# CI（または VERIFY_SKIP_SSH=true）ではクラスタに接続しない。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=automation/scripts/common.sh
source "$SCRIPT_DIR/common.sh"

if [[ "${CI:-}" == "true" || "${CI:-}" == "1" || "${VERIFY_SKIP_SSH:-}" == "true" ]]; then
  log_warning "CIモードのためクラスタの検証をスキップします（VERIFY_SKIP_SSH=true でもスキップ）"
  exit 0
fi

kubeconfig="${KUBECONFIG:-$HOME/.kube/config}"
kubeconfig="${kubeconfig%%:*}"
cp_ssh=()
k8s_ssh cp_ssh "$(control_plane_ip)"

log_status "kubeconfig を同期中: ${kubeconfig}"
mkdir -p "$(dirname "$kubeconfig")"
if [[ -f "$kubeconfig" ]]; then
  cp "$kubeconfig" "${kubeconfig}.bak-$(date +%Y%m%d_%H%M%S)"
fi
admin_conf="$("${cp_ssh[@]}" "sudo cat /etc/kubernetes/admin.conf")"
printf '%s\n' "$admin_conf" >"$kubeconfig"
chmod 600 "$kubeconfig"

log_status "ArgoCD の root Application を再読込中..."
cp_kubectl annotate application bootstrap-root -n argocd argocd.argoproj.io/refresh=hard --overwrite >/dev/null || true
sleep 5

"$SCRIPT_DIR/cluster-check.sh"
log_success "Phase 5 検証に成功しました"
