#!/bin/bash
# OCI の k3s に、自宅にしかない Secret を写す（docs/oci.md）。何度実行してもよい。
# - pulumi-esc-token: OCI の ESO が Pulumi ESC を読むため
# - grafana-admin: 自宅の ESO が 1 度だけ生成した Grafana の管理者（Grafana の DB を引き継ぐので同じにする）
# - postgresql-ca（ca.crt だけ）: 自宅の PostgreSQL の CA。OCI のアプリ（sandbox・sandbox-browser）と Grafana（observability）が TLS の検証に使う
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

user="$($KUBECTL -n observability get secret grafana-admin -o jsonpath='{.data.admin-user}')"
password="$($KUBECTL -n observability get secret grafana-admin -o jsonpath='{.data.admin-password}')"
[[ -n "$user" && -n "$password" ]] || { echo '自宅の grafana-admin が読めません' >&2; exit 1; }
# shellcheck disable=SC2087
ssh -o BatchMode=yes -o ConnectTimeout=10 -i "$SSH_KEY" "$SSH_USER@$SERVER" 'sudo k3s kubectl apply -f - >/dev/null' <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: observability
---
apiVersion: v1
kind: Secret
metadata:
  name: grafana-admin
  namespace: observability
type: Opaque
data:
  admin-user: $user
  admin-password: $password
YAML
echo 'OCI に grafana-admin を写した'

ca="$($KUBECTL -n sandbox get secret postgresql-ca -o jsonpath='{.data.ca\.crt}')"
[[ -n "$ca" ]] || { echo '自宅の postgresql-ca が読めません' >&2; exit 1; }
for ns in sandbox sandbox-browser observability; do
  # shellcheck disable=SC2087
  ssh -o BatchMode=yes -o ConnectTimeout=10 -i "$SSH_KEY" "$SSH_USER@$SERVER" 'sudo k3s kubectl apply -f - >/dev/null' <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $ns
---
apiVersion: v1
kind: Secret
metadata:
  name: postgresql-ca
  namespace: $ns
type: Opaque
data:
  ca.crt: $ca
YAML
done
echo 'OCI に postgresql-ca を写した'
