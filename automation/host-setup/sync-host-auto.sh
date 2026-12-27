#!/usr/bin/env bash
# root で実行する。ホストの自動化用の root 所有 clone（/opt/home-lab-k8s-auto）を main に合わせ、
# systemd の unit を写す。旧い自動更新・起動後確認の unit は無効にして消す。
set -euo pipefail

REPO_DIR="${HOST_AUTO_REPO_DIR:-/opt/home-lab-k8s-auto}"
UNIT_DIR="${UNIT_DIR:-/etc/systemd/system}"

if [[ -d "$REPO_DIR/.git" ]]; then
  git -C "$REPO_DIR" fetch --quiet origin main
  git -C "$REPO_DIR" reset --quiet --hard origin/main
fi

changed=0
for unit in \
  k8s-auto-upgrade.service \
  k8s-auto-upgrade.timer \
  k8s-auto-reboot-check.service; do
  if [[ -e "$UNIT_DIR/$unit" || -L "$UNIT_DIR/$unit" ]]; then
    systemctl disable --now --quiet "$unit" 2>/dev/null || true
    rm -f "$UNIT_DIR/$unit"
    changed=1
  fi
done

for unit in \
  k8s-auto-reboot.service \
  k8s-auto-reboot.timer; do
  src="$REPO_DIR/automation/host-setup/systemd/$unit"
  if ! cmp -s "$src" "$UNIT_DIR/$unit"; then
    install -m 0644 "$src" "$UNIT_DIR/$unit"
    changed=1
  fi
done

if (( changed )); then
  systemctl daemon-reload
fi
