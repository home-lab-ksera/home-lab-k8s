#!/bin/bash
# OCI の AMD Micro（always-free-vm-amd-1）に見張り番を入れる。
# 作業 PC から tailnet の A1 を踏み台にして、private IP へ SSH する。
#   automation/oci/watchdog/install.sh
# Slack の webhook は OCI の k3s の Secret alertmanager-slack から取る（SLACK_WEBHOOK_URL で上書き可）。
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$DIR/../../.." && pwd)"
WORKSPACE_DIR="$(cd "$ROOT_DIR/.." && pwd)"
HOST="${OCI_WATCHDOG_HOST:-10.20.1.6}"
JUMP="${OCI_WATCHDOG_JUMP:-oci-k8s-1.tailf0e718.ts.net}"
SSH_USER="${OCI_SSH_USER:-ubuntu}"
SSH_KEY="${OCI_SSH_KEY:-$HOME/.ssh/id_ed25519}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" -o "ProxyJump=$SSH_USER@$JUMP")

if [[ -z "${SLACK_WEBHOOK_URL:-}" ]]; then
  SLACK_WEBHOOK_URL="$("$WORKSPACE_DIR/scripts/oci-kube.sh" -n observability get secret alertmanager-slack -o jsonpath='{.data.webhook-url}' | base64 -d)"
fi
if [[ -z "$SLACK_WEBHOOK_URL" ]]; then
  echo "Slack の webhook URL を取得できませんでした" >&2
  exit 1
fi

ssh "${SSH_OPTS[@]}" "$SSH_USER@$HOST" "sudo install -d -m 0755 /opt/oci-watchdog /etc/oci-watchdog && sudo install -d -m 0700 /var/lib/oci-watchdog"
ssh "${SSH_OPTS[@]}" "$SSH_USER@$HOST" "sudo tee /opt/oci-watchdog/watchdog.sh >/dev/null && sudo chmod 0755 /opt/oci-watchdog/watchdog.sh" < "$DIR/watchdog.sh"
ssh "${SSH_OPTS[@]}" "$SSH_USER@$HOST" "sudo tee /etc/oci-watchdog/watchdog.env >/dev/null && sudo chmod 0600 /etc/oci-watchdog/watchdog.env" <<<"SLACK_WEBHOOK_URL=$SLACK_WEBHOOK_URL"
ssh "${SSH_OPTS[@]}" "$SSH_USER@$HOST" "sudo tee /etc/systemd/system/oci-watchdog.service >/dev/null" < "$DIR/oci-watchdog.service"
ssh "${SSH_OPTS[@]}" "$SSH_USER@$HOST" "sudo tee /etc/systemd/system/oci-watchdog.timer >/dev/null" < "$DIR/oci-watchdog.timer"
ssh "${SSH_OPTS[@]}" "$SSH_USER@$HOST" "sudo systemctl daemon-reload && sudo systemctl enable --now oci-watchdog.timer && sudo systemctl start oci-watchdog.service"
ssh "${SSH_OPTS[@]}" "$SSH_USER@$HOST" "systemctl is-enabled oci-watchdog.timer && systemctl list-timers --all oci-watchdog.timer --no-pager"
