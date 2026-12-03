#!/bin/bash
# OCI の k3s の ESO が Pulumi ESC を読めるよう、自宅の ESC の token を写す（tasks/oci-cluster.md）。何度実行してもよい。
#   KUBECTL=<自宅のクラスタの kubectl> automation/oci/secrets-bootstrap.sh
# 自宅では make bootstrap が直接作る Secret（docs/secrets.md）。Git には置かない。
set -euo pipefail

SERVER="${OCI_SERVER:-oci-k8s-1.tailf0e718.ts.net}"
SSH_USER="${OCI_SSH_USER:-ubuntu}"
SSH_KEY="${OCI_SSH_KEY:-$HOME/.ssh/id_ed25519}"
KUBECTL="${KUBECTL:-kubectl}"

token="$($KUBECTL -n external-secrets-system get secret pulumi-esc-token -o jsonpath='{.data.accessToken}')"
[[ -n "$token" ]] || { echo '自宅の pulumi-esc-token が読めません' >&2; exit 1; }
# token はここ（作業 PC）で埋め込み、標準入力で渡す。
# shellcheck disable=SC2087
ssh -o BatchMode=yes -o ConnectTimeout=10 -i "$SSH_KEY" "$SSH_USER@$SERVER" 'sudo k3s kubectl apply -f - >/dev/null' <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: external-secrets-system
---
apiVersion: v1
kind: Secret
metadata:
  name: pulumi-esc-token
  namespace: external-secrets-system
type: Opaque
data:
  accessToken: $token
YAML
echo 'OCI に pulumi-esc-token を写した'
