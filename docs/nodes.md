# ホストとノード

## ホスト

| 項目 | 値 |
|---|---|
| 機種 | Intel N100（4 コア、SMT なし）、RAM 15GiB、swap 4GiB（ファイル） |
| OS | Ubuntu 26.04 LTS |
| ディスク | NVMe 476GB（OS と VM のイメージ）、HDD 3.6TB（USB 接続の外付けケース Logitec LHR で RAID1、`/dev/sda1` → `/mnt/k8s-storage`） |
| LAN | Wi-Fi のみ（`192.168.10.11`）。有線は使っていない |
| 接続 | `ssh ksera@192.168.10.11`。`virsh` と `kubectl` をそのまま使える |

ホストの次の設定は [setup-host.sh](../automation/host-setup/setup-host.sh) と [setup-storage.sh](../automation/host-setup/setup-storage.sh) が入れます。手作業で残るのは Tailscale の参加（認証が要る）だけです。

- NFS: setup-storage.sh が `/mnt/k8s-storage/nfs-share` を `192.168.122.0/24` にだけ export します（`/etc/exports`）。
- ufw: setup-host.sh が VM のネットワークから node_exporter（9100）への接続を許可するルールを入れます（ufw 自体は有効にしていません）。
- `prometheus-node-exporter`: setup-host.sh が入れます。`192.168.122.1:9100`。textfile collector が apt の保留更新と再起動待ちを出力します。
  Debian の既定では `/mnt` 以下を収集しないため、`/etc/default/prometheus-node-exporter` の `ARGS` で
  `--collector.filesystem.mount-points-exclude` から `mnt` を外しています（HDD のアラートに必要）。
- unattended-upgrades: setup-host.sh が入れ、セキュリティ更新を毎日適用する設定にします。
- ホストの再起動: setup-host.sh が `k8s-auto-reboot.service` / `k8s-auto-reboot.timer` を入れ、日曜 13:30・15:30・17:30 に `/var/run/reboot-required` があるときだけ再起動します（[日常運用](operations.md#ホストの再起動)）。unit を変えたときは `make host-auto-install` を再実行します。
- Tailscale: パッケージと `tailscaled` は setup-host.sh が入れます。tailnet への参加は認証が要るので、
  ホストで `tailscale up --accept-routes=false` を手で実行します
  （クラスタの subnet router が広告する `192.168.122.0/24` は、ホスト自身の VM ネットワークのため）。

ホストの SSH は Wi-Fi 経由です。`wpa_supplicant` と NetworkManager を止めると接続が切れます。

### HDD

- RAID はケースの中で組まれていて、ホストからは 1 台のディスク（"H/W RAID1"）にしか見えません。
  **中の 2 台のどちらかが壊れても、ホストからは分かりません。** 気づく手段はケース前面の LED とブザーだけです。
- ホストから分かるのは「マウントが消えた」「読み取り専用になった」「空きが減った」で、
  それぞれ `HostStorageUnavailable`、`HostStorageReadOnly`、`HostStorageSpaceLow` が通知します。
- ケースは USB 3 のポートにつなぎます（5Gbps）。USB 2 のポートだと 480Mbps になり、NFS 上のすべてが遅くなります。
  確かめるには、ホストで `cat /sys/bus/usb/devices/*/speed` を見て、ケース（`idVendor` が `0789`）が `5000` であることを確認します。
- **VM が動いている間はケースを抜きません。** 抜くとファイルシステムが切り離され、NFS が止まります
  （戻し方は [障害対応](troubleshooting.md#hdd-が外れた)）。抜くときは、先に VM を止め、`/mnt/k8s-storage` をアンマウントします。

## VM

宣言は [variables.tf](../automation/infrastructure/variables.tf) と [main.tf](../automation/infrastructure/main.tf) です。
ゲスト OS は **Talos Linux**（公式の nocloud イメージ）で、SSH はありません。ホストの `talosctl`（`~/.talos/config`）と `kubectl`（`~/.kube/config`）で操作します。

| VM | vCPU / メモリ | ディスク | 役割 |
|---|---|---|---|
| `k8s-control-plane` | 2 / 6.25GiB | 50GiB | control-plane。アプリの Pod も動く |
| `k8s-worker2` | 4 / 6.75GiB | 60GiB | local-path の PV（PostgreSQL、Alloy）を持つ |

- CPU mode は `host-model`、memballoon の free page reporting を有効にしています。
- ノード名が `k8s-worker2` なのは、local-path の PV がこの名前に固定されているためです。名前を変えると PV を使えなくなります。
- machine config と `talosconfig` は `make phase2` が `automation/infrastructure/.talos/` に生成します（秘密を含むので Git 管理外）。
  `talosconfig` は `~/.talos/config` にも置きます。NoCloud の seed（cidata）で各ノードに渡し、ネットワークは MAC アドレスで NIC を選びます。
  Harbor の pull 用 robot の認証情報は `automation/settings.toml` の `[harbor]` から `RegistryAuthConfig` として machine config に入ります。
- local-path の実体は VM のディスク上の `/var/lib/local-path-provisioner` です。NFS の PV は kubelet が直接ホストの NFS をマウントします（VM にはマウントしません）。

### 容量の考え方

VM の合計は 6 vCPU / 13GiB で、ホストは 4 コア / 15GiB です。
control-plane は apiserver と workload を載せるため worker より多く（6.25GiB）を割り当てます。worker は memory requests（約 5GiB）が allocatable の 85% を超えない範囲にしています。
VM の合計がホストの実メモリに近いため、qemu のメモリがホストの swap に出ることがあり、
出入りが続くと control-plane の応答が遅くなります。`Host*` のアラートがこれを通知します（[監視](observability.md#アラート)）。

Grafana の「06 振り返り（7 日）」に、ホストのメモリの最小の空き、swap の使用と出入り、PSI、ノードごとの requests の割合があります。
`Host*` や `NodeRequestsHigh` が朝のまとめに届いたら、ホストで次を見て詳しく調べます。

```bash
free -m; swapon --show
cat /proc/pressure/cpu /proc/pressure/memory
ps -eo rss,args --sort=-rss | grep '[q]emu' | awk '{printf "%d MiB\n", $1/1024}'
kubectl describe node | grep -A8 'Allocated resources'
```

VM を縮めるときは、先に全ノードの memory requests の合計が縮小後の allocatable に収まることを確認します。

requests の見直しには VPA の recommender（`vpa` Application、updater と admission controller は無効）の推奨値を使えます。
VPA オブジェクトは `sandbox` の Rollout に置いています。`kubectl -n sandbox describe vpa <name>` の `Recommendation` で下限・目標値・上限が見られます。

## ノードに置いている設定

ノードの設定は Talos の machine config のパッチで決めます。`clean-and-deploy.sh` が `talosctl gen config` に当てて machine config を作ります。
稼働中のノードを変えるときは、パッチを直して PR にし、ノードに `talosctl --nodes <ip> patch mc` で当てます（Talos が該当するサービスを再起動します）。

| ファイル | 内容 |
|---|---|
| [talos/patches/common.yaml](../automation/infrastructure/talos/patches/common.yaml) | Cilium のため Flannel を無効化、kubelet の serving CSR（`serverTLSBootstrap`）と image GC（70% で開始、60% まで削除）、ノードのログの転送先、`/etc/hosts` の Harbor の名前、Harbor イメージの署名検証（`ImageVerificationConfig`）、ノードの ingress ファイアウォール（`NetworkDefaultActionConfig` / `NetworkRuleConfig`） |
| [talos/patches/controlplane.yaml](../automation/infrastructure/talos/patches/controlplane.yaml) | ホスト名、control-plane にも workload を載せる（taint なし、MetalLB の対象）、kubelet の systemReserved 200m / 512Mi と evictionHard memory.available 300Mi、API サーバーの監査ポリシー |

- Secret の保存時暗号化は Talos の既定（`KubeEtcdEncryptionConfig` の secretbox）です。鍵は machine config に含まれます。
- install image は `UnattendedInstallConfig`（`factory.talos.dev/nocloud-installer/<schematic>:<版>`）です。`talosctl gen config` の `--install-image` で入れ、Tuppr が次の版の image を解決するのに使います。schematic は [talos/schematic-id.txt](../automation/infrastructure/talos/schematic-id.txt) が正本で、`siderolabs/qemu-guest-agent` 拡張を含みます（ホストの libvirt から `virsh shutdown` / `virsh reboot` / `virsh domifaddr --source agent` を使える）。
- 監査ポリシーは `KubeAuditPolicyConfig` です。API サーバーの監査ログは Talos が `/var/log/audit/kube/kube-apiserver.log` に書きます（100MB × 10 世代、最大 30 日）。
- 監査で記録するのは、すべての変更操作、人の操作、Secret へのアクセスです。health 確認、metrics、lease の更新、ServiceAccount や kubelet などによる Secret 以外の読み取りは記録しません。
- カーネルの設定（br_netfilter など）は Talos が用意します。SCTP はカーネルモジュールとして読み込まなければよいので、追加の設定はしていません。

### イメージの署名検証

`harbor.internal.qroksera.com/sandbox/*` の自作イメージは、Talos の `ImageVerificationConfig` がノードの containerd の pull 時に cosign の keyless 署名を検証します（[アプリ配布](app-delivery.md#イメージの署名と検証)）。
一致しないイメージは検証せず許可します。検証に失敗した pull は拒否され、ノードにすでにあるイメージは再検証されません。
署名の取得には、machine config の `RegistryAuthConfig` に入れた Harbor の pull 用 robot の認証情報を使います。

### ノードの ingress ファイアウォール

`NetworkDefaultActionConfig` で既定を `block` にし、必要なホストポートだけを `NetworkRuleConfig` で許可しています。
対象はノードのサービスと hostNetwork の Pod で、Pod 間・Service 間の通信は Cilium の NetworkPolicy が扱います。
許可するのは、Talos API（50000-50001）、kube-apiserver（6443）、kubelet（10250）、etcd と controller-manager・scheduler（2379-2380・10257・10259）、
Cilium・MetalLB・Tetragon・alloy-node などの hostNetwork サービス（2112・4240・4244・6789・7946・9120・9234・9879・9962-9965・12345）、HostDNS（53）です。
送信元は VM のネットワーク（`192.168.122.0/24`）と Pod のネットワーク（`10.244.0.0/16`）に限り、etcd と controller-manager・scheduler は VM のネットワークだけです。
ルールを変えるときは `talosctl --nodes <ip> patch mc --mode=try` で適用し、Talos API に届かなくなったら自動で戻るようにします。

## kubelet の serving 証明書

kubelet は `serverTLSBootstrap: true` で、クラスタ CA が署名した証明書を 10250 番で使います。
VictoriaMetrics と metrics-server はこの証明書を検証して kubelet に接続します（`--kubelet-insecure-tls` は使いません）。

初回と更新（有効期間は 1 年）の CSR は、[kubelet-csr-approver](../manifests/bootstrap/applications/infrastructure/kubelet-csr-approver.yaml) が次の条件をすべて満たすときに承認します。

- 要求元が `system:node:<ノード名>` で、signer が `kubernetes.io/kubelet-serving`
- DNS の SAN がノード名と一致し、ノード名が `k8s-control-plane` か `k8s-worker<数字>`
- IP の SAN が `192.168.122.0/24` の中

ノード名はクラスタ DNS で引けないので、名前解決の確認は省いています。条件に合わない CSR は拒否せずに残すので、
1 時間たっても残っていると `KubeletServingCSRPending` が通知します。approver のログで理由を見て、要求元が正しければ手で承認します。
ノード名や VM のネットワークを変えたら、Application の values も直します。

```bash
kubectl -n kube-system logs deploy/kubelet-csr-approver
```

```bash
kubectl get csr | grep Pending
kubectl get csr <名前> -o jsonpath='{.spec.username}{"\n"}{.spec.signerName}{"\n"}'   # system:node:<ノード名> / kubernetes.io/kubelet-serving
kubectl certificate approve <名前>
```

全ノードの証明書を確かめるコマンドもあります。ホストから、各ノードの 10250 番がクラスタ CA の署名と InternalIP の SAN を持つ証明書を出しているかを、openssl で確かめます。承認はしません。

```bash
make kubelet-certificates
```

承認しないまま期限が切れると、メトリクスの収集と `kubectl top` が TLS 検証で失敗します（`KubeletVolumeScrapeUnavailable`）。
Pod の実行には影響しません。ノード名や IP を変えるときは、Terraform と kubelet-csr-approver の values の両方を直します。

## control-plane の証明書

Talos が API サーバーなどの証明書を発行・更新するため、証明書の期限切れと手動更新はありません。
Talos の更新で証明書も更新されます。

## Secret の暗号化と監査ログ

- **保存時暗号化**: Secret を secretbox で暗号化して etcd に保存します。鍵は machine config（`automation/infrastructure/.talos/` と `~/.talos/config` の配布元）にあり、
  Git には入れません。作り直すと新しい鍵になります。古い etcd snapshot を使う予定があるなら、古い machine config（鍵）を退避します。
- **監査ログ**: 設定は [talos/patches/controlplane.yaml](../automation/infrastructure/talos/patches/controlplane.yaml) の `KubeAuditPolicyConfig` です。
  Talos が `/var/log/audit/kube/kube-apiserver.log` に書き、Alloy（`alloy-node`）が Loki へ送ります。

注意点は次のとおりです。

- 監査ポリシーを変えるときはパッチを直して PR にし、control-plane に当てます。`talosctl --nodes 192.168.122.10 patch mc --patch @automation/infrastructure/talos/patches/controlplane.yaml`。
  Talos が API サーバーを再起動します。`/livez` が戻らなければ元に戻します。
- 監査ログはノードのローカルと Loki（7 日）にしかありません。
- 暗号鍵の確認は `talosctl --nodes 192.168.122.10 get machineconfig -o yaml` などで machine config を見ます（秘密を含むので扱いに注意）。

## ディスクを広げる

main.tf のサイズを変えても、既存の VM のディスクは広がりません。
`make phase2` は VM を作り直すため、拡張には使いません。稼働中の VM は `virsh blockresize` で広げます（Talos が EPHEMERAL のパーティションとファイルシステムを自動で広げます）。

```bash
vm=k8s-worker2-<suffix>          # virsh list で確認
virsh domblkinfo "$vm" vda
df -h /var/lib/libvirt/images
virsh blockresize "$vm" vda <新しいサイズ>B
talosctl --nodes 192.168.122.12 get volumestatus   # EPHEMERAL が広がったか
```

- 稼働中の qcow2 に `qemu-img resize` や `virsh vol-resize` は使いません。`virsh blockresize` を使います。
- 縮小はしません。

worker のディスクには、コンテナイメージ、ログ、local-path の PV、media worker の一時領域（最大 5GiB）が同居します。
空きが減ると `KubernetesNodeDiskSpaceLow`（12GiB または 20% 未満）と `KubernetesNodeDiskSpaceCritical`（9GiB または 15% 未満）が通知します。
