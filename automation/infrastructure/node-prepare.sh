#!/usr/bin/env bash
# 全ノード（control-plane と worker）で、kubeadm の前に要るものを入れる。root で実行する。
#   sudo node-prepare.sh <Kubernetes の minor（v1.36）> <kubelet などの apt の版（1.36.0-1.1）> <containerd.io の apt の版>
# containerd は稼働中のノードと同じ Docker の APT の containerd.io を使う（更新は make containerd）。
set -euo pipefail
kubernetes_minor="$1"
kubernetes_package="$2"
containerd_package="$3"
codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"

apt-get update
apt-get install -y apt-transport-https ca-certificates curl gpg
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${codename} stable" \
  >/etc/apt/sources.list.d/docker.list
curl -fsSL "https://pkgs.k8s.io/core:/stable:/${kubernetes_minor}/deb/Release.key" | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${kubernetes_minor}/deb/ /" \
  >/etc/apt/sources.list.d/kubernetes.list
apt-get update
# cri-tools（crictl）は kubeadm 1.36.6 から依存に含まれないので、明示して入れる
DEBIAN_FRONTEND=noninteractive apt-get install -y "containerd.io=${containerd_package}" cri-tools \
  "kubelet=${kubernetes_package}" "kubeadm=${kubernetes_package}" "kubectl=${kubernetes_package}"
# unattended-upgrades や手作業の apt upgrade で版が動かないよう固定する
apt-mark hold containerd.io kubelet kubeadm kubectl
apt-mark manual cri-tools

# カーネルモジュールと sysctl
printf '%s\n' br_netfilter overlay >/etc/modules-load.d/k8s.conf
modprobe br_netfilter
modprobe overlay
# SCTP は使わない。コンテナから SCTP 経由でホストの root を取る LPE（nginx2root）への対策。
echo 'install sctp /bin/false' >/etc/modprobe.d/disable-sctp.conf
cat >/etc/sysctl.d/k8s.conf <<'SYSCTL'
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
SYSCTL
sysctl --system >/dev/null

# containerd.io の既定の設定は CRI を無効にしているので、既定の全設定を書き出して cgroup を systemd にする
mkdir -p /etc/containerd
containerd config default >/etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
grep -q 'SystemdCgroup = true' /etc/containerd/config.toml || { echo 'containerd の SystemdCgroup を有効にできません' >&2; exit 1; }
systemctl enable containerd
systemctl restart containerd

# kubelet の drop-in の置き場所。/var/lib/kubelet/config.yaml は kubeadm upgrade で再生成されるため使わない。
mkdir -p /etc/kubernetes/kubelet.conf.d
echo 'KUBELET_EXTRA_ARGS=--config-dir=/etc/kubernetes/kubelet.conf.d' >/etc/default/kubelet
