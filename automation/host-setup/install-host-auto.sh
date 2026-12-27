#!/usr/bin/env bash
# ホストの再起動タイマーを入れる。一般ユーザーで実行し、必要な所だけ sudo を使う。
#   ~/home-lab-k8s-auto/automation/host-setup/install-host-auto.sh
# /opt/home-lab-k8s-auto に root 所有の clone を作り、systemd の unit を入れる。
# 旧い自動更新（k8s-auto-upgrade）と起動後確認の unit は sync-host-auto.sh が無効にして消す。
set -euo pipefail

ROOT_REPO=/opt/home-lab-k8s-auto
REPO_URL=https://github.com/home-lab-ksera/home-lab-k8s.git

if [[ "$(id -u)" -eq 0 ]]; then
  echo "root ではなく、一般ユーザーで実行してください（必要な所だけ sudo を使います）" >&2
  exit 1
fi

if [[ ! -d "$ROOT_REPO/.git" ]]; then
  sudo /usr/bin/git clone --quiet "$REPO_URL" "$ROOT_REPO"
else
  # 旧い clone の sync-host-auto.sh は旧い unit を前提にしているので、先に main へ揃える。
  sudo /usr/bin/git -C "$ROOT_REPO" fetch --quiet origin main
  sudo /usr/bin/git -C "$ROOT_REPO" reset --quiet --hard origin/main
fi

sudo "$ROOT_REPO/automation/host-setup/sync-host-auto.sh"

# timer は、まだ有効・起動していないときだけ有効にして始める。
# 動いている timer を触ると、その場で service が走ることがあるので start しない。
if ! /usr/bin/systemctl is-enabled --quiet k8s-auto-reboot.timer; then
  sudo /usr/bin/systemctl enable --quiet k8s-auto-reboot.timer
fi
if ! /usr/bin/systemctl is-active --quiet k8s-auto-reboot.timer && [[ ! -e /var/run/reboot-required ]]; then
  sudo /usr/bin/systemctl start --quiet k8s-auto-reboot.timer
fi

/usr/bin/systemctl list-timers k8s-auto-reboot.timer --no-pager
echo "旧 ~/home-lab-k8s-auto はもう使いません。不要なら消して構いません。"
