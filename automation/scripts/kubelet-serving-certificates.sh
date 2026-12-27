#!/usr/bin/env bash
# 全ノードの kubelet が、クラスタ CA の署名した serving 証明書（InternalIP の SAN つき）を出すまで待って確かめる。
# CSR の承認は kubelet-csr-approver（ArgoCD が入れる）がするので、ここでは承認しない。変更は何もしない。
#   kubelet-serving-certificates.sh            待って確かめる（既定 20 分まで）
# KUBELET_CERT_WAIT_SECONDS で待ち時間を変えられる。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=automation/scripts/common.sh
source "$SCRIPT_DIR/common.sh"
if [[ $# -gt 0 ]]; then
  echo 'Usage: kubelet-serving-certificates.sh' >&2
  exit 1
fi
wait_seconds="${KUBELET_CERT_WAIT_SECONDS:-1200}"
[[ "$wait_seconds" =~ ^[0-9]+$ ]] || { echo 'KUBELET_CERT_WAIT_SECONDS は秒数で指定します' >&2; exit 1; }

export KUBECONFIG="${KUBECONFIG:-$(kubeconfig_path)}"
ca_file="$(mktemp)"
trap 'rm -f "$ca_file"' EXIT
# クラスタ CA（秘密鍵ではない）。kubeconfig になければ kube-root-ca.crt の ConfigMap から取る。
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' 2>/dev/null | base64 -d >"$ca_file" 2>/dev/null || true
if [[ ! -s "$ca_file" ]]; then
  kubectl -n kube-system get configmap kube-root-ca.crt -o jsonpath='{.data.ca\.crt}' >"$ca_file"
fi
[[ -s "$ca_file" ]] || { echo 'クラスタ CA を取得できません' >&2; exit 1; }

check() {
  local name ip pem
  kubectl --request-timeout=15s wait --for=condition=Ready nodes --all --timeout=10s >/dev/null || { echo 'Ready でない Node がある'; return 1; }
  while read -r name ip; do
    [[ -n "$ip" ]] || { echo "${name}: InternalIP がない"; return 1; }
    # -verify_ip で IP の SAN を、-verify_return_error で CA の署名を確かめる。
    if ! pem="$(openssl s_client -connect "${ip}:10250" -CAfile "$ca_file" \
        -verify_ip "$ip" -verify_return_error </dev/null 2>/dev/null | openssl x509 2>/dev/null)"; then
      echo "${name}: クラスタ CA の署名と ${ip} の SAN を持つ証明書を出していない（CSR が未承認の可能性）"
      return 1
    fi
    openssl x509 -noout -checkend 86400 <<<"$pem" >/dev/null || { echo "${name}: 証明書の残りが 1 日以下"; return 1; }
  done < <(kubectl --request-timeout=15s get nodes \
    -o jsonpath='{range .items[*]}{.metadata.name} {.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
}

deadline=$((SECONDS + wait_seconds))
while ! reason="$(check)"; do
  if (( SECONDS >= deadline )); then
    echo "kubelet serving 証明書の検証に失敗しました: ${reason}" >&2
    kubectl get csr 2>/dev/null | grep -E 'kubelet-serving.*Pending' >&2 || true
    exit 1
  fi
  echo "証明書の準備待ち: ${reason}"
  sleep 10
done
echo '全ノードの Ready・クラスタ CA の署名・InternalIP の SAN・有効期限を確認しました'
