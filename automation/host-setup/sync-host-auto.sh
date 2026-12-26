#!/usr/bin/env bash
# root で実行する。ホストの自動化用の root 所有 clone（/opt/home-lab-k8s-auto）を main に合わせ、
# systemd の unit を写す。ホストの timer が動くたびに ExecStartPre から呼ばれる。
# main にマージしたスクリプトや unit の変更は、ここで自動的に反映される（再設置は要らない）。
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
  k8s-auto-reboot.service \
  k8s-auto-reboot.timer \
  k8s-auto-reboot-check.service; do
  src="$REPO_DIR/automation/host-setup/systemd/$unit"
  if ! cmp -s "$src" "$UNIT_DIR/$unit"; then
    install -m 0644 "$src" "$UNIT_DIR/$unit"
    changed=1
  fi
done

if (( changed )); then
  systemctl daemon-reload
  systemctl enable --quiet k8s-auto-upgrade.timer k8s-auto-reboot.timer k8s-auto-reboot-check.service
  systemctl start --quiet k8s-auto-upgrade.timer k8s-auto-reboot.timer
fi
