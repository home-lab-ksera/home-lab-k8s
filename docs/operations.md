# 日常運用

普段は Slack の通知を待つだけで足ります。通知が来たら [障害対応](troubleshooting.md) と [監視](observability.md#アラート) を見ます。

## 日々の確認

```bash
kubectl config current-context
kubectl get nodes -o wide
kubectl -n argocd get applications
kubectl get pods -A | grep -vE 'Running|Completed'
kubectl get events -A --sort-by='.lastTimestamp' | tail -20
```

正常な状態は、Node が Ready、すべての Application（root の `bootstrap-root` を含む。OCI のものも）が Synced / Healthy、Slack で発火中のアラートがないことです。

目的別の確認先:

| 見たいもの | コマンド・場所 |
|---|---|
| アラート、容量、ログ | Grafana（[監視](observability.md#画面)） |
| Secret の同期 | `kubectl get externalsecrets -A` |
| 経路と証明書 | `kubectl get gateway,httproute -A`、`kubectl get certificate -A` |
| ボリューム | `kubectl get pvc -A`、ホストの `df -h /mnt/k8s-storage` |
| 定期処理 | `kubectl get cronjobs,jobs -A` |
| 配布されたイメージ | [アプリ配布の確認](app-delivery.md#確認) |
| アプリの入れ替わり（Rollout） | `kubectl -n sandbox get rollout`、`kubectl -n sandbox describe rollout <name>`（OCI は `scripts/oci-kube.sh`） |
| イメージの脆弱性 | `kubectl -n sandbox get vulnerabilityreports`（OCI は `scripts/oci-kube.sh -n sandbox get vulnerabilityreports`）、Grafana の `trivy_image_vulnerabilities` |

## メンテナンスの時間

止まる処理は、録画（home-camera、19:00〜翌 09:00）をしない**日曜の昼**に集めています。
worker の drain や再起動が録画中に起きると、書きかけのファイルが残り、`CameraPartialSegment` の手当てが要るためです。

| 時刻（JST） | 処理 |
|---|---|
| 日曜 09:00〜10:59 | Renovate が止まる更新（Talos、Kubernetes、PostgreSQL、Harbor、RustFS）の PR を作り、CI が通れば自動マージする（[更新](updates.md#自動マージ)） |
| 日曜 09:15〜12:15（Kubernetes は 09:45〜） | Talos と Kubernetes の自動更新（Tuppr。ノードの drain を含む。[更新](updates.md#talos-と-kubernetes)） |
| 日曜 13:30・15:30・17:30 | ホストの再起動（`reboot-required` のときだけ。[下記](#ホストの再起動)） |
| 毎日 14:00 | descheduler が、drain で control-plane に寄った Pod を worker へ戻す（[下記](#pod-の偏りを戻す)） |

Talos や Kubernetes の PR を手でマージしても、適用は次の日曜のこの時間です。急ぐときは PR で CR の `maintenance.windows` を外してマージします。

## 定期処理

| CronJob | 時刻（JST） | 内容 |
|---|---|---|
| database / `postgresql-cnpg-daily`（ScheduledBackup） | 毎日 03:00 | CNPG のベースバックアップ |
| database / `postgresql-cnpg-restore-drill` | 日曜 04:30 | 最新のバックアップの復元訓練 |
| rustfs / `rustfs-scanner-monitor` | 15 分ごと | scanner の状態とバケット使用量を metrics に |
| sandbox / `hitomi-monitor` | 02:55 から 4 時間ごと | 収集 |
| sandbox / `hitomi-metrics` | 5 分ごと | 収集の業務状態を metrics に |
| sandbox / `hitomi-pdf-monitor` | 00:50、07:50 | メディアの取得計画 |
| sandbox / `media-reconcile` | 毎時 20 分 | 期限の整理 |
| sandbox / `media-verify-objects` | 毎日 04:40 | S3 の実在確認 |
| sandbox / `home-camera-summary` | 毎日 09:30 | 前の晩の動きの区間を Slack へ |
| sandbox / `market-collector-sp500` | 火〜土 07:30 | S&P500 の構成銘柄と日足 |
| sandbox / `market-collector-nikkei225` | 月〜金 17:30 | 日経225 の構成銘柄と日足 |
| kube-system / `descheduler` | 毎日 14:00 | Pod の偏りを戻す |
| kube-system / `kube-bench` | 日曜 03:00 | CIS Kubernetes Benchmark を control-plane で実行（Talos 向けの `--skip` つき。FAIL で通知。[監視](observability.md#セキュリティの監視)） |

このほか、Harbor の保持ルール（03:00）と GC（03:30）が Harbor の中で動きます。
Trivy Operator は 24 時間ごとに自宅と OCI の `sandbox` のイメージを再スキャンします（CronJob ではなく operator が作る Job。結果は `VulnerabilityReport`）。

Job が失敗すると `KubernetesCronJobFailed` が通知します。

```bash
kubectl -n <namespace> get jobs
kubectl -n <namespace> logs job/<job>
```

手で再実行すると、通知や書き込みがもう一度起きます。何をする Job かを確かめてから実行します。

```bash
kubectl -n <namespace> create job "<name>-manual-$(date +%s)" --from=cronjob/<cronjob>
```

## 手作業が要るもの

自動化していない定期作業です。どれもアラートが知らせます。

| きっかけ | 作業 |
|---|---|
| `KubeletServingCSRPending`（自動承認の条件に合わなかったとき） | [CSR を確かめて承認する](nodes.md#kubelet-の-serving-証明書) |
| `HostRebootRequired`（7 日以上、再起動待ちのとき） | `systemctl list-timers k8s-auto-reboot.timer` と `journalctl -u k8s-auto-reboot` を確かめ、ホストを再起動する（下記） |
| Renovate の major の PR（自動マージの対象外） | 確認してマージする（[更新](updates.md#自動マージ)） |
| 朝のまとめに `ContainerMemoryNearLimit`、`ContainerOOMKilled`、`NodeRequestsHigh`、`*DiskFillingUp` | [容量の考え方](nodes.md#容量の考え方)、[リソースを見直す](#リソースを見直す) |
| `KubernetesCronJobFailed` の `kube-bench` | レポートを Loki で見て、FAIL の項目を確かめる（[監視](observability.md#セキュリティの監視)） |
| `trivy_image_vulnerabilities` や `VulnerabilityReport` に HIGH / CRITICAL | 依存を上げるか、ベースイメージを更新する（[監視](observability.md#セキュリティの監視)） |
| Argo Rollout が Degraded / Progressing のまま | [Argo Rollouts](troubleshooting.md#argo-rollouts) を見て、Pod の状態と Rollout のイベントを確かめる |
| Trivy のスキャン Job が失敗、`VulnerabilityReport` が更新されない | [Trivy Operator](troubleshooting.md#trivy-operator) を見る |

## ホストの再起動

unattended-upgrades がカーネルなどを入れて `/var/run/reboot-required` を置くと、ホストの `k8s-auto-reboot.timer` が**日曜 13:30・15:30・17:30** に `k8s-auto-reboot.service` を起動します。
unit は [automation/host-setup/systemd/](../automation/host-setup/systemd/) にあり、シェルスクリプトは使いません。

- `ConditionPathExists=/var/run/reboot-required` があるときだけ `/usr/bin/systemctl reboot` を実行します。再起動が要らなければスキップします。
- 起動前後の Slack 通知と、起動後の復旧確認はしません。再起動後に戻らないものがあれば、既存のアラート（`KubernetesNodeNotReady`、`ArgoCDApplicationUnhealthy`、`Host*`、デッドマンスイッチ）が通知します。
- CronJob の実行待ちや Kubernetes の更新中の判定はしません。13:30 は Tuppr のメンテナンス時間（09:15〜12:15）の後なので、通常は重なりません。
- ホストは Wi-Fi だけなので、起動後にネットワークが戻らないとホストに入れません。そのときはデッドマンスイッチが知らせます。

```bash
# ホストで
systemctl list-timers k8s-auto-reboot.timer
journalctl -u k8s-auto-reboot -n 50 --no-pager
sudo /usr/bin/systemctl start k8s-auto-reboot.service   # 今すぐ再起動（reboot-required があるときだけ）
```

**設置**（ホストで実行し、sudo のパスワードを聞かれます。`make host-auto-install` でも同じです）:

```bash
git clone https://github.com/home-lab-ksera/home-lab-k8s.git ~/home-lab-k8s-auto
~/home-lab-k8s-auto/automation/host-setup/install-host-auto.sh
```

`install-host-auto.sh` は `/opt/home-lab-k8s-auto` に root 所有の clone を作り、unit を写して timer を有効にします。
旧い自動更新（`k8s-auto-upgrade`）と起動後確認の unit は無効にして消します。unit を変えたときはもう一度実行します（ホストで動くスクリプトはなくなりました）。
止めるときは `sudo /usr/bin/systemctl disable --now k8s-auto-reboot.timer` です。

## Pod の偏りを戻す

worker は 1 台なので、Kubernetes の更新で drain すると、worker の Pod はすべて control-plane に移り、そのまま残ります。
control-plane の requests が埋まると、次の drain で Pod が載らなくなります。

[descheduler](../manifests/bootstrap/applications/infrastructure/descheduler.yaml)（CronJob、毎日 14:00）が、requests の割合を見て戻します。

- control-plane の CPU かメモリの requests が 70% を超え、worker が CPU 50%・メモリ 60% 未満なら、control-plane の Pod を追い出す。scheduler が空いている worker に置き直す
- 追い出すのは、移った先に載れる Pod だけ（local-path の PV を持つ Pod は動かない）。DaemonSet、static Pod、system-critical の Pod は対象外
- replica 1 のサービス（api-hub、RustFS、Harbor など）は、追い出されると数十秒止まる

```bash
kubectl -n kube-system logs job/<descheduler の Job> | grep -E 'classified|Evicted'
kubectl describe node | grep -A8 'Allocated resources'
```

## ホストを再起動したあと

VM は libvirt の autostart で自動的に起動し、クラスタは放っておいても戻ります。VM を作り直すことはありません。

手で確認したいときは、ホストで次を実行します。

```bash
virsh list --all
sudo /usr/sbin/exportfs -v
kubectl get nodes -o wide
kubectl -n argocd get applications
```

- NFS が export されている（`sudo /usr/sbin/exportfs -v`）。export がないと、NFS を使う Pod（RustFS、Harbor、VictoriaMetrics、home-camera）が起動しません。
- 全 Application が Healthy に戻る。
- 戻らないものがあれば、既存のアラート（`KubernetesNodeNotReady`、`ArgoCDApplicationUnhealthy`、`Host*`、デッドマンスイッチ）が通知します。
- 録画中に止めた場合、`CameraPartialSegment` が出ることがあります（[home-camera](apps.md#home-camera)）。

ホストの sudo はパスワードが要り、`/usr/sbin` が PATH にありません。コマンドはフルパスで書きます。

再起動する前に、hitomi や media の Job が動いていないか見ておくと、やり直しが減ります。

## ノードを保守する

1 台ずつ行います。replica 1 のサービスはその間止まります。

```bash
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data
# 作業する
kubectl uncordon <node>
```

- `k8s-worker2` を drain すると、PostgreSQL は `k8s-control-plane` のインスタンスへ切り替わります（drain を戻すと worker2 のインスタンスを再同期します）。Loki、Grafana は他のノードへ移れず、戻すまで止まります（local-path の PV がこのノードにあるため）。
- `--delete-emptydir-data` で、media worker の取得中のファイルなど emptyDir の中身は消えます。取得は再試行されます。
- drain が進まないときは理由を見ます。`--force` を機械的に足しません。

Talos と Kubernetes の版を上げる手順は [更新](updates.md#talos-と-kubernetes) にあります。

## リソースを見直す

requests と memory の limit は、7 日間の実測の最大値に余裕を足して決めています。CPU の limit は、基本的に付けません。
`ContainerMemoryNearLimit` と `ContainerOOMKilled` が毎朝のまとめに届きます。Grafana の「06 振り返り（7 日）」で limit の使用率を見て、VMUI で実測を取って見直します。

```promql
max by (namespace, container) (
  max_over_time(container_memory_working_set_bytes{job="kubelet-resources", namespace="sandbox"}[7d])
) / 1024 / 1024
```

```promql
max by (namespace, container) (
  max_over_time(rate(container_cpu_usage_seconds_total{job="kubelet-resources", namespace="sandbox"}[2m])[7d:2m])
)
```

- 収集は 30 秒間隔なので、それより短い山は見えません。OOM（exit 137）が出たら、グラフに現れていなくても limit を上げます。
- 普段の小さい値だけを見て下げません。重い処理（録画の送信、大きな動画の取得、イメージの push）を含む期間で見ます。
- VPA の推奨値（`kubectl -n sandbox describe vpa <name>` の `Recommendation`）も見直しの材料にします（`sandbox` の Rollout に置いています。[ホストとノード](nodes.md#容量の考え方)）。
- Harbor と RustFS は chart の values で設定します。`automation/tests/ci/test_platform_resources.py` が、全コンテナに requests と memory の limit があることを検査します。
