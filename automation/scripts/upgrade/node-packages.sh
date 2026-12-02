#!/usr/bin/env bash
# ノードの上で root で実行する（upgrade.sh が ssh の標準入力で送る）。
# APT を目標の minor に向け、指定したパッケージを目標の版で入れて固定する。kubelet を入れたら再起動する。
#   node-packages.sh <版（1.36.6）> <minor（1.36）> <package...>
set -euo pipefail
version="$1" minor="$2"
shift 2
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${minor}/deb/ /" \
  >"${APT_SOURCES_DIR:-/etc/apt/sources.list.d}/kubernetes.list"
apt-get update -y
# apt の版は 1.36.0-1.1 のように後ろに番号が付く。
# awk は途中で exit しない（apt-cache が SIGPIPE で終わり、pipefail で止まる）。
package_version="$(apt-cache madison "$1" | awk -F'|' -v v="${version}-" '
  { gsub(/ /, "", $2) }
  index($2, v) == 1 && found == "" { found = $2 }
  END { print found }')"
if [[ -z "$package_version" ]]; then
  echo "$1 ${version} が pkgs.k8s.io にありません" >&2
  exit 1
fi
packages=()
for package in "$@"; do packages+=("${package}=${package_version}"); done
# cri-tools（crictl）は kubeadm 1.36.6 から依存に含まれないので、明示して入れる
if [[ " $* " == *" kubeadm "* ]]; then packages+=(cri-tools); fi
apt-get install -y --allow-change-held-packages "${packages[@]}"
# 依存で入った版の更新では「自動で入った」扱いのまま残り、autoremove で消える。手動の扱いにする
if [[ " $* " == *" kubeadm "* ]]; then apt-mark manual cri-tools; fi
# unattended-upgrades や手作業の apt upgrade で版が動かないよう固定する
apt-mark hold "$@"
if [[ " $* " == *" kubelet "* ]]; then
  systemctl daemon-reload
  systemctl restart kubelet
fi
