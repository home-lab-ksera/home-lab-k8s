#!/usr/bin/env bash
# ホストの自動化（k8s-auto-upgrade と k8s-auto-reboot）を入れる。一般ユーザーで実行し、必要な所だけ sudo を使う。
#   ~/home-lab-k8s-auto/automation/host-setup/install-host-auto.sh
# /opt/home-lab-k8s-auto に root 所有の clone を作り、systemd の unit を入れる。
# 以降は main にマージすると、次の timer 実行時に sync-host-auto.sh が clone と unit を自動で更新する。
set -euo pipefail

ROOT_REPO=/opt/home-lab-k8s-auto
REPO_URL=https://github.com/home-lab-ksera/home-lab-k8s.git
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
RUN_USER="$(id -un)"
RUN_GROUP="$(id -gn)"

if [[ "$(id -u)" -eq 0 ]]; then
  echo "root ではなく、一般ユーザーで実行してください（必要な所だけ sudo を使います）" >&2
  exit 1
fi

if [[ ! -d "$ROOT_REPO/.git" ]]; then
  sudo /usr/bin/git clone --quiet "$REPO_URL" "$ROOT_REPO"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
umask 077
settings="$ROOT_REPO/automation/settings.toml"
if [[ ! -f "$settings" ]]; then
  if [[ -f "$REPO_DIR/automation/settings.toml" ]]; then
    cp "$REPO_DIR/automation/settings.toml" "$tmp/settings"
  else
    # 通知先は Alertmanager と同じ Slack。クラスタが止まっていても送れるよう、ここで写しておく
    webhook_url="$(kubectl -n observability get secret alertmanager-slack -o jsonpath='{.data.webhook-url}' 2>/dev/null | base64 -d 2>/dev/null || true)"
    if [[ -z "$webhook_url" ]]; then
      echo "警告: Slack の Webhook を取得できませんでした。通知は journald だけになります" >&2
    fi
    cat >"$tmp/settings" <<SETTINGS
# ホストの自動化用（install-host-auto.sh が生成）。Git 管理外。
[kubernetes]
user = "k8suser"
ssh_key_path = ""

[upgrade]
gate_retries = 3
gate_retry_wait_seconds = 30

[network]
control_plane_ip = "192.168.122.10"

[auto_upgrade]
slack_webhook_url = "${webhook_url}"
SETTINGS
  fi
  sudo /usr/bin/install -o root -g "$RUN_GROUP" -m 0640 "$tmp/settings" "$settings"
fi

sudo "$ROOT_REPO/automation/host-setup/sync-host-auto.sh"

# timer と起動後の確認の service は、まだ有効・起動していないときだけ有効にして始める。
# 毎回の同期で start しない（動いている timer を触ると、その場で service が走ることがある）。
for unit in k8s-auto-upgrade.timer k8s-auto-reboot.timer; do
  if ! /usr/bin/systemctl is-enabled --quiet "$unit"; then
    sudo /usr/bin/systemctl enable --quiet "$unit"
  fi
done
if ! /usr/bin/systemctl is-enabled --quiet k8s-auto-reboot-check.service; then
  sudo /usr/bin/systemctl enable --quiet k8s-auto-reboot-check.service
fi
for unit in k8s-auto-upgrade.timer k8s-auto-reboot.timer; do
  if ! /usr/bin/systemctl is-active --quiet "$unit"; then
    sudo /usr/bin/systemctl start --quiet "$unit"
  fi
done

# 以前の設置（root 所有の写しと env）は使わない。
sudo /usr/bin/rm -rf /usr/local/lib/k8s-auto-reboot
sudo /usr/bin/rm -f /etc/k8s-auto-reboot.env

echo "--- 判定（dry-run）---"
"$ROOT_REPO/automation/scripts/upgrade/auto-upgrade.sh" --dry-run

/usr/bin/systemctl list-timers k8s-auto-upgrade.timer k8s-auto-reboot.timer --no-pager
echo "旧 ~/home-lab-k8s-auto はもう使いません。不要なら消して構いません。"
