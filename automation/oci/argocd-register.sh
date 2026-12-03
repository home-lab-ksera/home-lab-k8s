#!/bin/bash
# 自宅の ArgoCD に OCI の k3s を登録する（tasks/oci-cluster.md の段階 1）。何度実行してもよい。
#   KUBECTL=<自宅のクラスタの kubectl> automation/oci/argocd-register.sh
# OCI 側に argocd-manager（cluster-admin）の ServiceAccount と token を作り、
# 自宅の argocd に、ArgoCD のクラスタの Secret（cluster-oci）を作る。宛先は egress の Service（argocd/oci-k8s-api）。
# token は Git にも ESC にも置かない（作り直すときは、このスクリプトを流し直す）。
set -euo pipefail

SERVER="${OCI_SERVER:-oci-k8s-1.tailf0e718.ts.net}"
SSH_USER="${OCI_SSH_USER:-ubuntu}"
SSH_KEY="${OCI_SSH_KEY:-$HOME/.ssh/id_ed25519}"
KUBECTL="${KUBECTL:-kubectl}"
API_URL=https://oci-k8s-api.argocd.svc.cluster.local:6443

oci_kubectl() {
  ssh -o BatchMode=yes -o ConnectTimeout=10 -i "$SSH_KEY" "$SSH_USER@$SERVER" "sudo k3s kubectl $*"
}

oci_kubectl apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: argocd-manager
  namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: argocd-manager
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
  - kind: ServiceAccount
    name: argocd-manager
    namespace: kube-system
---
apiVersion: v1
kind: Secret
metadata:
  name: argocd-manager-token
  namespace: kube-system
  annotations:
    kubernetes.io/service-account.name: argocd-manager
type: kubernetes.io/service-account-token
YAML

token="" ca=""
for _ in $(seq 1 30); do
  token="$(oci_kubectl -n kube-system get secret argocd-manager-token -o "jsonpath='{.data.token}'" | base64 -d)"
  ca="$(oci_kubectl -n kube-system get secret argocd-manager-token -o "jsonpath='{.data.ca\.crt}'")"
  [[ -n "$token" && -n "$ca" ]] && break
  sleep 2
done
[[ -n "$token" && -n "$ca" ]] || { echo 'argocd-manager の token ができません' >&2; exit 1; }

config="$(python3 -c 'import json, sys; print(json.dumps({"bearerToken": sys.argv[1], "tlsClientConfig": {"caData": sys.argv[2], "serverName": sys.argv[3]}}))' \
  "$token" "$ca" "$SERVER")"
python3 - "$config" "$API_URL" <<'PY' | $KUBECTL apply -f - >/dev/null
import json, sys
config, server = sys.argv[1:3]
print(json.dumps({
    "apiVersion": "v1",
    "kind": "Secret",
    "metadata": {
        "name": "cluster-oci",
        "namespace": "argocd",
        "labels": {"argocd.argoproj.io/secret-type": "cluster"},
    },
    "type": "Opaque",
    "stringData": {"name": "oci", "server": server, "config": config},
}))
PY
echo "ArgoCD に oci（$API_URL）を登録した"
