#!/usr/bin/env bash
# k8s-auto-reboot.timer をホストに入れる。k8s-auto-upgrade と同じ、自動更新専用の clone から一般ユーザーで実行する。
#   ~/home-lab-k8s-auto/automation/host-setup/install-auto-reboot.sh
# スクリプトは root 所有の場所に写して実行する（root で動くので、ユーザーが書き換えられる clone から直接は動かさない）。
# スクリプトを変えたら、もう一度実行して写し直す。何度実行してもよい。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
SETTINGS_FILE="$REPO_DIR/automation/settings.toml"
UNIT_DIR="${UNIT_DIR:-/etc/systemd/system}"
LIB_DIR=/usr/local/lib/k8s-auto-reboot
ENV_FILE=/etc/k8s-auto-reboot.env
RUN_USER="$(id -un)"

if [[ "$(id -u)" -eq 0 ]]; then
  echo "root ではなく、clone の所有者で実行してください（設置だけ sudo を使います）" >&2
  exit 1
fi

# 通知先は k8s-auto-upgrade と同じ（install-auto-upgrade.sh が settings.toml に写した Slack）。
webhook_url="$(sed -n 's/^slack_webhook_url *= *"\(.*\)"$/\1/p' "$SETTINGS_FILE" 2>/dev/null | head -n 1)"
if [[ -z "$webhook_url" ]]; then
  echo "警告: $SETTINGS_FILE に slack_webhook_url がありません。通知は journald だけになります" >&2
fi

echo "--- 判定（dry-run）---"
KUBECONFIG="$HOME/.kube/config" K8S_AUTO_REBOOT_ENV=/dev/null RUN_USER="$RUN_USER" REPO_DIR="$REPO_DIR" \
  "$REPO_DIR/automation/scripts/host/auto-reboot.sh" --dry-run

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
umask 077
cat >"$tmp/env" <<ENV
# install-auto-reboot.sh が生成。
RUN_USER=${RUN_USER}
REPO_DIR=${REPO_DIR}
SLACK_WEBHOOK_URL=${webhook_url}
ENV

sudo /usr/bin/install -d -m 0755 "$LIB_DIR"
sudo /usr/bin/install -m 0755 "$REPO_DIR/automation/scripts/host/auto-reboot.sh" "$LIB_DIR/auto-reboot.sh"
sudo /usr/bin/install -m 0600 "$tmp/env" "$ENV_FILE"
sudo /usr/bin/install -m 0644 "$SCRIPT_DIR/systemd/k8s-auto-reboot.service" "$SCRIPT_DIR/systemd/k8s-auto-reboot.timer" \
  "$SCRIPT_DIR/systemd/k8s-auto-reboot-check.service" "$UNIT_DIR/"
sudo /usr/bin/systemctl daemon-reload
sudo /usr/bin/systemctl enable k8s-auto-reboot-check.service
sudo /usr/bin/systemctl enable --now k8s-auto-reboot.timer
/usr/bin/systemctl list-timers k8s-auto-reboot.timer --no-pager
