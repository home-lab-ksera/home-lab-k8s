# 監視

監視の本体（保存・ルール・通知・画面）は OCI の k3s にあり（[oci/observability/](../manifests/oci/observability/)、Application `oci-observability`）、
自宅（[platform/observability/](../manifests/platform/observability/)、Application `observability`）は集めて送るだけです。
自宅が止まっても、監視と通知は OCI で動き続けます。ルール・ダッシュボード・Grafana と Loki の設定は [config/](../manifests/platform/observability/config/) を両方で共有します。

## 構成

| 場所 | コンポーネント | 役割 | データ |
|---|---|---|---|
| OCI | VictoriaMetrics | メトリクスの保存、VMUI、OCI のクラスタ自身の収集（`site="oci"`） | local-path、30 日 |
| OCI | vmalert | 30 秒ごとにルールを評価 | 状態は VictoriaMetrics に保存 |
| OCI | Alertmanager | 通知の集約と送信 | local-path（silence を保存） |
| OCI | Grafana | ダッシュボード、探索 | local-path（内部 DB、SQLite） |
| OCI | Loki | 自宅・OCI の全 namespace の Pod ログと、ノードのログ（自宅は Talos のサービス・カーネルログ）・監査ログ | local-path、7 日 |
| OCI | Alloy | OCI のクラスタの Pod ログの収集 | local-path（送信待ち） |
| OCI | blackbox exporter | 外からの外形監視（下記） | なし |
| 両方 | kube-state-metrics | Kubernetes、ArgoCD、ESO、Gateway、Certificate の状態 | なし |
| 自宅 | vmagent | 自宅の収集（[scrape-config.yaml](../manifests/platform/observability/scrape-config.yaml)）。`site="home"` を付けて OCI に送る | 送れない間は emptyDir に 1Gi まで |
| 自宅 | Alloy | 自宅のクラスタの Pod ログ・Kubernetes イベントの収集と転送、外形監視（`site="home"`） | local-path（送信待ち） |
| 自宅 | metrics-server | `kubectl top` | なし |
| 自宅 | Tetragon | eBPF の実行監視（exec・exit）。イベントは Pod のログに出て Loki へ、`tetragon_events_total` は vmagent が読む | なし |
| 両方 | Trivy Operator | 自宅・OCI の sandbox のイメージを 24 時間ごとに再スキャンし、`VulnerabilityReport` などの CRD に残す | CRD（TTL 24 時間） |
| 自宅 | node-problem-detector | カーネルのハング・読み取り専用ファイルシステムを Node condition とイベントにする | なし |
| 自宅 | kube-bench | 週 1 回 CIS Kubernetes Benchmark を control-plane で実行。ログは Loki へ | なし |

自宅から OCI へは Tailscale の egress（[oci-egress.yaml](../manifests/platform/observability/oci-egress.yaml)、`tag:k8s-egress`）で送り、
OCI 側は VictoriaMetrics・Loki・Grafana・Alertmanager を tailnet に出しています（`tag:oci-svc`）。Alertmanager は Tuppr が Talos 更新中の silence を作るのにも使います。
自宅からのメトリクスが 10 分届かないと `HomeSiteMetricsMissing`（critical）が出ます。

## 画面

- Grafana: `https://grafana.internal.qroksera.com`（自宅の Gateway から OCI の Grafana へ中継）
- VMUI: `https://observability.internal.qroksera.com/vmui/`（同じく OCI の VictoriaMetrics へ中継）

どちらも自宅の Gateway を通るので、自宅が止まっている間は開けません。

| ダッシュボード | 内容 |
|---|---|
| 01 全体概要 | Node、Pod、ArgoCD、CPU とメモリ、requests |
| 02 アプリ・ログ | アプリや CronJob を選ぶと、配下の全 Pod のログと CPU・メモリを表示。ログは「キーワード（ログ）」で絞り込める（空欄なら全件） |
| 03 ストレージ | PVC の容量、ノードのディスク |
| 04 PostgreSQL / SQL | registry DB の統計と SQL の実行 |
| 05 株価 / 銘柄 | market DB。指数と銘柄を選び、終値（移動平均）・出来高・直近 15 営業日・MVP 指標・組み入れ履歴を表示。下の表で指数全体の MVP 指標を一覧 |
| 06 振り返り（7 日） | 7 日に発火したアラート（warning を含む）、再起動の上位、memory limit の使用率、CPU throttling の最大、ディスクの空きと満杯までの日数、ホストのメモリ・swap・PSI、Node の requests、自宅に外から届かなかった時間と応答時間 |
| 07 Tuppr 更新 | Tuppr の Talos・Kubernetes 更新のフェーズ、ノードの進捗、所要時間、health check、hook、メンテナンス時間（chart のダッシュボードを `tuppr-dashboard.json` に写したもの） |

ダッシュボードとデータソースは [config/](../manifests/platform/observability/config/) の JSON / YAML が正本です。UI で変えても、Pod の再作成で Git の内容に戻ります。

Grafana の初回の管理者は `admin` で、パスワードは Secret にあります（UI で変えたあとは一致しません）。

```bash
kubectl -n observability get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
```

Alertmanager と vmalert の画面は port-forward で見ます。

```bash
kubectl -n observability port-forward svc/alertmanager 9093:9093    # http://localhost:9093/
kubectl -n observability port-forward svc/vmalert 8880:8880          # http://localhost:8880/vmalert/
```

## メトリクス

自宅の分は [scrape-config.yaml](../manifests/platform/observability/scrape-config.yaml)（vmagent）、OCI のクラスタ自身の分は [oci/observability/victoria-metrics.yaml](../manifests/oci/observability/victoria-metrics.yaml) の scrape 設定が正本です。
自宅の系列には `site="home"`、OCI の系列には `site="oci"` が付きます。

| job | 対象 |
|---|---|
| `kube-state-metrics` | Kubernetes のオブジェクトの状態 |
| `kubelet-volume-stats`、`kubelet-resources` | 各ノードの kubelet（10250）。PVC の容量、Pod の CPU とメモリ |
| `kubelet-node-filesystem` | 各ノードのルートディスクの容量と使用量だけ（60 秒間隔） |
| `kubelet-cadvisor-throttling` | 各ノードの CPU limit による throttling（CFS の periods と throttled periods、60 秒間隔） |
| `host-node` | ホストの node_exporter（`192.168.122.1:9100`） |
| `kubernetes-pods-annotated` | `prometheus.io/scrape` の annotation を付けた Pod（Tetragon の agent など） |
| `hubble` | 各ノードの Cilium の Hubble（拒否・ポリシーの判定・DNS の問い合わせ。`source` / `destination` は namespace/ワークロード名） |
| `trivy-operator` | Trivy Operator の検出結果（`trivy_image_vulnerabilities` など） |

- kubelet には ServiceAccount の token で接続し、クラスタ CA で証明書を検証します（[serving 証明書](nodes.md#kubelet-の-serving-証明書) が前提）。
  権限は `nodes/metrics` の `get` だけで、`nodes/proxy` は与えていません。
- アプリの metrics を集めるには、Pod に annotation を付け、VictoriaMetrics からの受信を [NetworkPolicy](network-policy.md#許可を足す) で許可します。
- CPU throttling は CPU limit があるコンテナでだけ出ます。アラートは鳴らさず、「06 振り返り（7 日）」で見ます。

## ログ

自宅と OCI の Alloy（Deployment）が、それぞれのクラスタの全 namespace の Pod のログを Kubernetes の API 経由で集め、
Loki に送ります（自宅は [config.alloy](../manifests/platform/observability/config/config.alloy)、OCI は [alloy-config.alloy](../manifests/oci/observability/alloy-config.alloy)）。
`cluster` は自宅が `home-lab`、OCI が `oci-k3s` です。保持は 7 日です。

```logql
{cluster="home-lab", namespace="sandbox", container="api-hub"}
{cluster="home-lab", namespace="argocd"}
{cluster="oci-k3s", namespace="sandbox"}
{job="kubernetes-events", cluster="home-lab", namespace="sandbox"}
```

Kubernetes のイベント（Warning など）も、Alloy の `loki.source.kubernetes_events` が集めて `job="kubernetes-events"` で Loki に送ります。
イベントは API サーバーに 1 時間ほどしか残らないので、履歴は Loki で見ます。

### セキュリティの監視

- **Tetragon**: 自宅の全ノードで動き、`sandbox` の exec・exit のイベントを JSON で Pod のログに出します。
  ログは `{namespace="tetragon", container="export-stdout"}` で見ます。`kube-system` と `cilium` のイベントは出しません。
  イベントは観測だけで、`sandbox` の Pod が `curl`・`wget`・`nc`・`ncat`・`socat`・`ssh` を実行しようとしたときは
  `TracingPolicyNamespaced sandbox-deny-network-tools`（[tetragon-policy.yaml](../manifests/platform/shared-config/sandbox/tetragon-policy.yaml)）が SIGKILL で止めます。
  シェルは残しています（`kubectl exec` での調査のため）。
- **Trivy Operator**: 自宅と OCI の `sandbox` の Pod が使うイメージを 24 時間ごとに再スキャンし、`VulnerabilityReport`（HIGH / CRITICAL、修正済みのみ）を作ります。
  DB は `trivy-system` の Trivy サーバー（`trivy-service`、local-path 2Gi）が持ち、スキャン Job はクライアントとして問い合わせます。
  複数コンテナの Pod を同時にスキャンしてもキャッシュが競合しません。`kubectl -n sandbox get vulnerabilityreports`（OCI は `scripts/oci-kube.sh -n sandbox get vulnerabilityreports`）か、
  Grafana の `trivy_image_vulnerabilities` で見ます。ビルド時の Trivy と同じ基準です。
- **node-problem-detector**: `KernelDeadlock` と `ReadonlyFilesystem` の Node condition を付けます。True になると
  `KubernetesNodeFilesystemReadOnly`（critical）か `KubernetesNodeKernelDeadlock`（warning）が通知します。
- **kube-bench**: 日曜 03:00 に control-plane で CIS ベンチマーク（`cis-1.10`）を実行し、FAIL が 1 件以上なら Job が失敗します（`KubernetesCronJobFailed`）。
  レポートは `{namespace="kube-system", pod=~"kube-bench-.*"}` で見ます。
  Talos では static Pod の定義ファイル等がないため、Talos のドキュメントの expected false positives を CronJob の `--skip` で除外しています。
  新しい FAIL が出たときだけ通知します。

ノードのログと API サーバーの監査ログは、DaemonSet の `alloy-node`（[node-logs.alloy](../manifests/platform/observability/config/node-logs.alloy)）が集めます。
自宅は Talos の machine config がノードのサービスログを `127.0.0.1:5140`、カーネルログを `127.0.0.1:5141` へ JSON lines で送り、hostNetwork の `alloy-node` が受けます。
OCI は k3s のノードの journald を読みます。`cluster` は自宅が `home-lab`、OCI が `oci-k3s` です。
hostPath と hostNetwork を使うため、`node-logs` namespace（enforce: privileged）に置きます。

```logql
{job="talos", cluster="home-lab", node="k8s-control-plane"}
{job="talos", cluster="home-lab", node="k8s-control-plane", service="kubelet"}
{job="talos", cluster="home-lab", node="k8s-control-plane", kernel="true"}
{job="apiserver-audit", cluster="home-lab"}
```

- 自宅の Talos ログは `node`・`service`・`level` のラベルが付き、カーネルログは `kernel="true"` です。
- 監査ログは自宅の control-plane の `/var/log/audit/kube/*.log` だけです（[Secret の暗号化と監査ログ](nodes.md#secret-の暗号化と監査ログ)）。
  2 日以上更新のない回転済みのファイルは読みません。OCI の k3s は監査ログをファイルに出していないので、journald だけです。
- 自宅の Alloy が集めるのは、`sandbox` と基盤の namespace（`argocd`、`harbor`、`database`、`observability`、`kube-system` など）です。
  一覧は `config.alloy` の `discovery.kubernetes` が正本です。
- 「02 アプリ・ログ」は、[workload-rules.yaml](../manifests/platform/observability/config/workload-rules.yaml) が記録する
  「Pod がどのアプリに属するか」を使ってログをまとめます。CronJob は CronJob 名、ほかは Pod の `app.kubernetes.io/name` → `app` → 所有者名の順です。
  消えた Pod のログも、保持期間内なら選べます。

## 外形監視

Alloy が 1 分ごとに、クラスタ内から次を確認します（[config.alloy](../manifests/platform/observability/config/config.alloy) の `target`）。

- ArgoCD、Harbor、Grafana、blog、api-hub、rsshub、dashboard の HTTPS 応答（CoreDNS → Gateway → TLS → アプリ）
- Split DNS（`192.168.122.101`）の名前解決
- API サーバーの `/livez`

クラスタの中からの確認なので、LAN や tailnet の端末から届くか（MetalLB の広告、subnet router）は分かりません。それは次の「外から」で見ます。

### 外から

OCI の blackbox exporter（[blackbox-exporter.yaml](../manifests/oci/observability/blackbox-exporter.yaml)）が 1 分ごとに、利用者と同じ経路で確かめます。
対象は OCI の VictoriaMetrics の scrape 設定（job `outside-probe`）です。

| `via` | 対象（`target`） | 通る経路 |
|---|---|---|
| `tailnet` | `argocd`、`harbor`、`dashboard`、`api-hub` の HTTPS、`split-dns`（`192.168.122.101` が Gateway の VIP を答えるか） | OCI の DNS → 自宅の Split DNS → ノードの tailnet → subnet router → MetalLB → 自宅の Gateway |
| `internet` | `blog-public`（`https://blog.qroksera.com/`） | Cloudflare → OCI の security list・host firewall → 公開の Gateway |

- 中からの確認（`EndpointProbeFailed`）が通り、外からだけ失敗するなら、経路（subnet router、Split DNS、MetalLB の広告、Tailscale の許可）の故障です。
- `tailnet` の結果は、自宅の回線（Wi-Fi）が切れていた時間の記録を兼ねます。「06 振り返り」で 7 日の合計と応答時間を見ます。
- 自宅のメトリクスも途絶えている間（停電・回線・Wi-Fi）は、`OutsideProbeFailed` を出さずに `HomeSiteMetricsMissing` に任せます。

### k3s の外から（AMD Micro の見張り番）

OCI の AMD Micro `always-free-vm-amd-1`（10.20.1.6）で、k3s に依存しない見張り番を 1 分ごとに動かします（`/opt/oci-watchdog/watchdog.sh`、systemd timer）。
k3s の外なので、OCI の k3s や Alertmanager が落ちても動きます。確認する対象は、k3s API（`10.20.1.86:6443/livez` が 401）、A1 2 台の SSH（22）、`https://blog.qroksera.com/`（200）、
`https://argocd-webhook.qroksera.com/api/webhook` の POST（400/401/403）です。3 回続けて失敗すると Slack に critical を送り、復旧時に resolved を送ります（未復旧の再通知は 4 時間ごと）。
Slack の webhook は Secret `alertmanager-slack` と同じです。設置は [automation/oci/watchdog/install.sh](../automation/oci/watchdog/install.sh)（A1 を踏み台にして private IP へ SSH する）。

### APM Synthetic（OCI マネージド）

OCI の APM ドメイン `always-free-apm` に REST モニターを 2 つ置きます（`outside-blog-public`、`outside-argocd-webhook`）。東京のパブリック vantage point から 15 分ごとに実行し
（無料枠 10 回/時のうち 8 回/時）、失敗すると OCI Monitoring のアラーム（`apm-outside-blog-public`、`apm-outside-argocd-webhook`、`oracle_apm_synthetics` の `Availability`、5 分継続、4 時間ごとに再通知）が
Notifications のトピック `always-free-notifications` に送ります。通知先はメール購読で、初回の確認メールのリンクを開くまで届きません。モニターとアラームは Git の外（OCI の API で作成）です。

## アラート

式と継続時間は [alert-rules.yaml](../manifests/platform/observability/config/alert-rules.yaml) が正本です。
ルールには [promtool のテスト](../automation/tests/observability/) があり、変えたらテストも直します。

| 分類 | アラート | 条件の概要 |
|---|---|---|
| クラスタ | `KubernetesNodeNotReady`、`KubernetesPodNotReady`、`KubernetesPodRestarting` | NotReady、15 分間に 3 回以上の再起動 |
| | `KubernetesNodeFilesystemReadOnly`、`KubernetesNodeKernelDeadlock` | node-problem-detector の Node condition が True（5 分続く） |
| | `KubernetesDeploymentUnavailable`、`KubernetesDaemonSetUnavailable`、`KubernetesStatefulSetUnavailable` | Deployment・DaemonSet・StatefulSet の必要 replica / Pod が足りない（10 分。Pod が作られない admission 拒否も含む） |
| | `KubernetesCronJobFailed` | 直近 6 時間に始まった Job が失敗（即時通知） |
| | `KubernetesPVCNotBound`、`KubernetesVolumeSpaceLow` / `Critical` | PVC が Pending、空き 20% / 10% 未満 |
| | `KubernetesNodeDiskSpaceLow` / `Critical`、`KubernetesNodeDiskMetricsUnavailable` | ノードのルートディスクの空き、計測の欠損 |
| | `KubernetesNodeDiskFillingUp`、`HostDiskFillingUp` | 空きが 4 割を切っていて、3 日の減り方のままだと 14 日以内に埋まる（6 時間続く） |
| GitOps・基盤 | `ArgoCDApplicationOutOfSync`、`ArgoCDApplicationUnhealthy`、`ArgoCDApplicationProgressing` | 15 分 / 10 分 / 3 時間続く（Progressing は CronJob の実行中と区別するため長め）。アプリは Rollout なので、Deployment ではなく ArgoCD の Rollout health で見る |
| | `ExternalSecretNotReady`、`GatewayNotProgrammed`、`HTTPRouteNotReady`、`CertificateNotReady` | Ready・Programmed・Accepted・ResolvedRefs でない |
| | `CiliumAgentUnavailable`、`CiliumOperatorUnavailable` | Cilium の agent・operator の停止 |
| | `NetworkPolicyDrops` | NetworkPolicy で拒否された通信が 15 分続く（許可の不足か想定外の通信。相手は Hubble で見る） |
| 証明書 | `EndpointCertificateExpiring`（14 日未満）、`KubeletServingCSRPending` | [対処](nodes.md#kubelet-の-serving-証明書) |
| 外形 | `EndpointProbeFailed`、`EndpointProbeMissing` | 応答や名前解決の失敗が 5 分、結果の欠損が 15 分 |
| | `OutsideProbeFailed`、`OutsideProbeMissing` | 外から（OCI）の失敗が 5 分、結果の欠損が 15 分 |
| ホスト | `HostMetricsUnavailable`、`HostMemoryLow`、`HostSwapThrashing`、`HostCPUPressure`、`HostDiskSpaceLow` | [容量の考え方](nodes.md#容量の考え方) |
| | `HostStorageUnavailable`、`HostStorageReadOnly`（critical）、`HostStorageSpaceLow` | NFS の実体の HDD。[HDD](nodes.md#hdd)、[戻し方](troubleshooting.md#hdd-が外れた) |
| | `HostRebootRequired`、`HostSecurityUpdatesPending` | 7 日続く（再起動は[日曜に自動](operations.md#ホストの再起動)なので、タイマーや条件の異常のときだけ鳴る） |
| データ | `PostgreSQLBackupStale`、`PostgreSQLRestoreDrillStale` | CNPG のバックアップが 26 時間、復元訓練が 8 日成功していない |
| | `CooklogBackupStale`、`CooklogRestoreDrillStale` | レシピの OCI バックアップ・復元訓練が 33 / 35 日成功していない |
| | `RustFSScannerStalled`、`RustFSScannerMonitorMissing` | [scanner](storage.md#scanner) |
| 更新 | `TalosUpgradeFailed`、`TalosUpgradeNodeFailed`、`KubernetesUpgradeFailed`（critical）、`TalosUpgradeStuck`、`KubernetesUpgradeStuck`（warning） | Tuppr の更新の失敗・詰まり。[更新](updates.md#talos-と-kubernetes) |
| 監視自体 | `KubeStateMetricsUnavailable`、`KubeletVolumeScrapeUnavailable` | 収集の失敗 |
| 資源 | `ContainerMemoryNearLimit`、`ContainerOOMKilled`、`NodeRequestsHigh` | limit の 90% を 30 分、OOMKilled、requests が allocatable の 85% を 1 時間。[リソースを見直す](operations.md#リソースを見直す) |
| アプリ | `ApplicationQueue*`、`Camera*` | 下記 |

監視していないもの: RAID の中の 2 台それぞれの状態、LAN からの到達（tailnet からは OCI が見る）、復元した DB でアプリが動くか。

HTTPRoute の状態は kube-state-metrics のカスタムリソースのメトリクスで見ます。kube-state-metrics は配列の入れ子を回せないので、
`Accepted` は `status.parents[].conditions[0]`、`ResolvedRefs` は `conditions[1]` から取ります（NGF はこの順に並べます）。

## 通知

- **Slack（critical）**: Alertmanager が `severity=critical` のアラートを、発火と復旧の両方とも即時に送ります。集約の待ちは 30 秒、未復旧の再通知は 4 時間ごとです
  （[alertmanager.yaml](../manifests/platform/observability/config/alertmanager.yaml)）。Webhook は Secret `alertmanager-slack` です。
- **Slack（warning、毎朝のまとめ）**: warning は、毎朝 09:00〜09:30 JST の窓の中でだけ、その時点で発火中のものを 1 通にまとめて送ります（`slack-digest`）。
  窓の外で発火して朝までに直ったものは届きません。ただし `KubernetesCronJobFailed` と `KubernetesPodNotReady` は、
  夜間に起きてまとめの前に解消することがあるため、まとめを待たずに即時で送ります（発火と復旧）。7 日の様子は Grafana の「06 振り返り（7 日）」で見ます。
- **デッドマンスイッチ**: 常に発火している `Watchdog` を、Alertmanager が 1 分ごとに healthchecks.io へ送ります（Secret `alertmanager-heartbeat`）。
  クラスタ、ホスト、回線、vmalert、Alertmanager のどれが止まっても送信が途絶え、healthchecks.io がクラスタの外から通知します。
  healthchecks.io 側の設定（Period 5 分 / Grace 5 分、通知先）は Git にありません。

Tuppr の Talos 更新中は、ノードの再起動で想定どおり鳴るアラートを Tuppr が Alertmanager の silence で止めます（[更新](updates.md#talos-と-kubernetes)）。

ArgoCD の同期の成功・失敗は、ArgoCD が別に通知します（[GitOps](gitops.md#通知)）。

## アプリのキュー

Pod が Ready でも、仕事が進んでいるとは限りません。アプリは自分のキューの状態を metrics で出し、それを監視しています。

| queue ラベル | 出どころ | 内容 |
|---|---|---|
| `notifications` | api-hub:3000 | Slack への配送 |
| `hitomi_items` | hitomi-metrics（CronJob、VictoriaMetrics へ push） | 収集した項目の処理 |
| `media` | media-api:3000 | メディアの取得 |

主な metrics:

- `application_queue_jobs{queue,state}`: 状態ごとの件数
- `application_queue_oldest_pending_age_seconds{queue}`: いちばん古い未完了の経過時間
- `application_queue_last_success_timestamp_seconds{queue}`: 最後に成功した時刻
- `application_failure_records{queue,disposition}`: 失敗の件数（`unreviewed` / `acknowledged` / `excluded`）

```promql
sum by (queue, state) (max by (queue, state) (application_queue_jobs{namespace="sandbox"}))
```

| アラート | 条件 | 最初に見るところ |
|---|---|---|
| `ApplicationQueueFailed` | 通知に failed / uncertain がある | dashboard の「通知」で本文とエラーを見て、Slack に届いているか確認してから 1 件ずつ再試行する（`GET /notifications` の一覧）。一括で再送しない |
| `ApplicationQueueBacklog` | 通知は 15 分、media と収集は 2 時間たっても未完了 | worker のログ、DB、S3、取得元。減っているのか止まっているのかを見る |
| `ApplicationQueueMetricsUnavailable` | metrics を取れない | Pod、NetworkPolicy、DB 接続。DB 障害のときに worker を再起動し続けない |
| `CameraRecordingStalled`、`CameraNotRecording` | 録画する時間帯なのにファイルが確定しない | recorder のログ、カメラへの接続 |
| `CameraSpoolBlocked`、`CameraUploadBacklog` | spool が上限、未送信が溜まっている | uploader のログ、api-hub、S3 |
| `CameraPartialSegment`、`CameraInvalidManifest` | 書きかけ、壊れたファイルがある | [home-camera](apps.md#home-camera) の隔離手順 |
| `CameraSpoolStatisticsUnavailable` | spool の集計に失敗 | recorder のログ、NFS |

キューが空の時間帯は、最後の成功が古くても通知しません。取得や収集の個々の失敗（取得元の 403・5xx・通信切れなど）は通知しません。自動の再試行が続き、記録は hitomi の管理 CLI か dashboard の「失敗の管理」で見ます。確認済みや対象外にした失敗は、滞留の通知からも外れます。

各 worker は、キューが空のときに確認の間隔を 1 秒から 30 秒まで延ばします。新しい仕事が処理され始めるまで、最大 30 秒ほど待つことがあります。

## 動かないとき

```bash
kubectl -n observability get pods,pvc,externalsecrets,cronjobs
kubectl -n observability logs deployment/vmalert --tail=50
kubectl -n observability logs deployment/alertmanager --tail=50
kubectl -n observability logs deployment/alloy --tail=50
```

VMUI の `/targets` で、収集に失敗している対象とエラーを見られます。
