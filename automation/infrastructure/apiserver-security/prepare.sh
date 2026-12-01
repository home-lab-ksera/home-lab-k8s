#!/usr/bin/env bash
# control-plane で API サーバーの保存時暗号化と監査ログの準備をする。root で実行する。
# 暗号鍵は VM の中だけで作り、Terraform の state や provisioner の出力に出さない。
# 既にある鍵は触らない（作り直すと、保存済みの Secret が読めなくなる）。何度実行してもよい。
#   sudo prepare.sh <audit-policy.yaml>
set -euo pipefail
umask 077

SECURITY_DIR="${SECURITY_DIR:-/etc/kubernetes/security}"
AUDIT_DIR="${AUDIT_DIR:-/var/log/kubernetes/audit}"
policy_source="${1:?audit-policy.yaml を指定してください}"

install -d -m 0700 "$SECURITY_DIR" "$AUDIT_DIR"

keyfile="$SECURITY_DIR/encryption-config.yaml"
if [[ -e "$keyfile" ]]; then
  # 壊れていても作り直さない。人が確かめる。
  grep -q 'aescbc:' "$keyfile" || { echo "$keyfile に aescbc の鍵がありません。自動では直しません" >&2; exit 1; }
  chmod 0600 "$keyfile"
else
  tmp="$(mktemp "$SECURITY_DIR/.encryption-config.XXXXXX")"
  cat >"$tmp" <<CONFIG
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources:
      - secrets
    providers:
      - aescbc:
          keys:
            - name: key1
              secret: $(head -c 32 /dev/urandom | base64 -w0)
      - identity: {}
CONFIG
  mv "$tmp" "$keyfile"
fi

install -m 0600 "$policy_source" "$SECURITY_DIR/audit-policy.yaml"
