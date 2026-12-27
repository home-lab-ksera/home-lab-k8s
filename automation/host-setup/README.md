# Phase 1: Host Setup

Ubuntu ホスト（今は 26.04 LTS）で home-lab-k8s の Talos VM / Kubernetes 構築前提を準備します。通常の実行入口は repo root の `make phase1` です。

## 実行入口

```bash
make phase1
```

実体は `automation/host-setup/setup-host.sh` です。`make all` の先頭でも同じ処理を実行します。

## 実行内容

- QEMU/KVM + libvirt と基本ツールのインストール
- Terraform（VM の構築）、Docker（検証の toolchain）、kubectl のインストール。kubectl の APT は [kubernetes-upgrade.yaml](../../manifests/platform/tuppr/kubernetes-upgrade.yaml) の minor に合わせる
- `prometheus-node-exporter`（`/mnt` も収集）と `unattended-upgrades`、ufw のルール（VM のネットワークから 9100 番だけ許可）、Tailscale のインストール
- `libvirt` / `kvm` / `docker` グループへのユーザー追加
- `libvirtd` / `docker` / `tailscaled` の有効化（Tailscale の tailnet への参加は `tailscale up --accept-routes=false` を手で実行）
- ホストの再起動タイマー（`k8s-auto-reboot.timer`、日曜 13:30・15:30・17:30 に `reboot-required` のときだけ再起動）の設置
- 仮想化サポートの確認

検証用の mise toolchain は [検証手順](../../docs/validation.md) を参照してください。

## ストレージ補助スクリプト

外部USBストレージやNFS共有をローカルで準備する場合のみ手動で使います。

```bash
automation/host-setup/setup-storage.sh
automation/host-setup/verify-setup.sh   # 準備ができているかの確認（変更はしない）
```

`setup-storage.sh` は対話式でストレージデバイスを選択し、パーティションや `/etc/fstab` を変更する可能性があります。実行前に対象デバイスとバックアップを確認してください。

## 次のステップ

`make phase1` 後はログアウト/ログインしてグループメンバーシップを反映し、次へ進みます。

```bash
make phase2
make bootstrap
make phase5
```

全体を通す場合は `make all` を使います。

## トラブルシューティング

- 仮想化が無効な場合は BIOS/UEFI で Intel VT-x / AMD-V を有効化します。
- グループメンバーシップが反映されない場合はログアウト/ログイン、または `newgrp libvirt && newgrp docker` を実行します。
- ストレージデバイスが認識されない場合は `lsblk` や `fdisk -l` で対象を確認します。
- NFS設定が失敗する場合は `/etc/exports` と `nfs-kernel-server` の状態を確認します。

```bash
systemctl status libvirtd
systemctl status docker
systemctl status nfs-kernel-server
journalctl -u libvirtd
journalctl -u docker
journalctl -u nfs-kernel-server
```
