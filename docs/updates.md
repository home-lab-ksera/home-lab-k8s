# 更新

| 対象 | 方法 |
|---|---|
| 公開イメージ、外部の Helm chart（RustFS を含む）、ArgoCD、GitHub Actions | Renovate の PR。minor・patch は自動マージ、major は手でマージ（下記） |
| 追加した platform のアプリ（Tuppr、Argo Rollouts、Tetragon、Trivy Operator、trust-manager、VPA、kube-bench、node-problem-detector） | Renovate の PR。Argo Rollouts は自宅と OCI を 1 つの PR にまとめる。下の「追加したアプリの更新で見ること」 |
| PostgreSQL | minor は Renovate の自動マージ、major は手作業（バックアップと pg_upgrade） |
| Gateway API の CRD | [upstream-manifests.yml](../.github/workflows/upstream-manifests.yml) が最新のリリースを取り込んで PR を作る。互換性を確かめて手でマージ（下記） |
| Harbor の chart | [upstream-manifests.yml](../.github/workflows/upstream-manifests.yml) が最新の chart を同梱（`vendor-charts`）に取り込んで PR を作る。DB のバックアップを取って手でマージ（下記） |
| 自作アプリのイメージ | 自動（[アプリ配布](app-delivery.md)） |
| アプリのリポジトリの依存 | 各リポジトリの Renovate の PR。major 以外は CI が通れば自動マージ（下記） |
| Talos と Kubernetes | Renovate の PR が自動でマージされ、Tuppr が日曜のメンテナンス時間に Talos → Kubernetes の順に自動で適用（下記） |
| OCI の k3s | Renovate が [plans.yaml](../manifests/oci/platform/system-upgrade/plans.yaml) の版の PR を作り（minor は 1 つずつ、日曜のメンテナンスの時間に自動マージ）、system-upgrade-controller が server、agent の順に上げる |
| OCI の system-upgrade-controller | [upstream-manifests.yml](../.github/workflows/upstream-manifests.yml) が最新のリリースの配布物（`crd.yaml`、`system-upgrade-controller.yaml`）を取り込んで PR を作る。手でマージ（下記） |
| OCI のノードの OS | unattended-upgrades がセキュリティ更新を入れ、再起動が要るときは kured（`oci-kured`）が**日曜 04:00〜06:00 JST** に 1 台ずつ drain して再起動する。Slack に知らせる |
| ホストの OS | unattended-upgrades。再起動は日曜 13:30・15:30・17:30 に自動（[日常運用](operations.md#ホストの再起動)） |

major 以外（minor・patch）は CI が通ると自動でマージされます。データを持つもの、ArgoCD、Kubernetes も同じです。major だけは手で確かめてマージします。

## Renovate（このリポジトリ）

Mend Renovate の GitHub App（アプリのリポジトリと同じ）が、[renovate.json](../renovate.json) の設定で PR を作ります。
PR は普通の PR として CI（`validate`、`platform-configs`、`setup-behavior`）を起動します。

- 対象は `manifests/` のコンテナイメージ、bootstrap の Application が指す Helm chart、RustFS の chart（`helmCharts`）、ArgoCD 本体、`.github/` の GitHub Actions、Tuppr の `TalosUpgrade` / `KubernetesUpgrade` の CR です。
- 公開から 3 日待ちます。同時に開く PR は 3 件までです。
- major の更新は、Dependency Dashboard（issue）でチェックを入れてから PR が作られます。
- Loki と Alloy、VictoriaMetrics と vmalert、PostgreSQL は、それぞれ 1 つの PR にまとまります。
  CloudNativePG の operator と Barman Cloud Plugin の chart は、それぞれ別の PR になります。
- Argo Rollouts の chart は、自宅（`platform/argo-rollouts.yaml`）と OCI（`oci/argo-rollouts.yaml`）の 2 つの Application を 1 つの PR にまとめます。
- [talos-upgrade.yaml](../manifests/platform/tuppr/talos-upgrade.yaml)（Talos の版）と [kubernetes-upgrade.yaml](../manifests/platform/tuppr/kubernetes-upgrade.yaml)（Kubernetes の版）の CR も対象です。minor はそれぞれ 1 つずつ PR になり、公開から 7 日待ちます。TalosUpgrade の pre-hook の talosctl イメージも Talos と同じ版に揃えます。
- `targetRevision: HEAD`、自作イメージの `latest`、Gateway API の CRD、Harbor の chart（同梱）、共通 workflow（`@main`）、`automation/` は対象外です。

App の動きは [Renovate の画面](https://developer.mend.io/github/home-lab-ksera/home-lab-k8s) と Dependency Dashboard（issue）で見ます。
設定の誤りは、CI の `platform-configs` が `renovate-config-validator --strict` で落とします。

### 自動マージ

minor・patch の PR は、Renovate が GitHub の auto-merge を有効にして作り、必須チェック（`validate`、`platform-configs`、`setup-behavior`）が通るとそのままマージされます。
公開から 3 日待つ設定は自動マージにも効きます。major は Dependency Dashboard で承認してから PR が作られ、手でマージします。

データを持つもの（PostgreSQL、Loki、VictoriaMetrics、Grafana、Harbor、RustFS）、ArgoCD、Talos、Kubernetes も、minor・patch は自動でマージされます。
止まる更新（Talos、Kubernetes、PostgreSQL、Harbor、RustFS）は、日曜 09:00〜10:59 にだけ PR が作られて自動マージされます（[メンテナンスの時間](operations.md#メンテナンスの時間)）。Talos と Kubernetes はその日の 12:15 までにクラスタの更新が始まります（Tuppr がノードを 1 台ずつ drain・再起動し、API サーバーが短く止まります）。ArgoCD は `argocd-core` も prune するので、新しい版で不要になったリソースも自動で消えます（CRD は `Prune=false` で残ります）。

自動マージを止めたいときは、Dependency Dashboard の issue か PR で auto-merge を外すか、該当のパッケージに `"automerge": false` の packageRule を足します。
自動でマージされた更新も、壊れていれば Slack のアラートで分かります。戻すときは、その commit を revert する PR を作ります。

### マージの前に見ること

- 描画結果で、リソース名、selector、PVC、Secret の参照が変わっていないか。CRD が変わるか。
- データを持つもの（PostgreSQL、Harbor、RustFS、Loki、VictoriaMetrics）は、リリースノートで保存形式の変更を確かめる。
  形式が変わる更新は、古い版に戻しても復旧できません。
- 反映後は、Application の状態だけでなく、そのサービスを実際に使って確かめる。

**NGINX Gateway Fabric** を上げるときは、対応する Gateway API の CRD の版を確かめます。CRD が先です
（[gateway-api/](../manifests/infrastructure/networking/nginx-gateway-fabric/gateway-api/) のファイルを差し替えて反映を確認してから、chart を上げる）。
反映後に Gateway と Route の状態、Harbor への push（本文サイズの制限解除）、nature-remo の送信元制限を確かめます。

### 同梱している upstream の配布物

[upstream-manifests.yml](../.github/workflows/upstream-manifests.yml) が月曜 06:00 JST に、
[update-upstream-manifests.sh](../automation/scripts/ci/update-upstream-manifests.sh) で次の最新リリースを取り込み、PR を作ります。自動マージはしません。
PR の作成には、GitHub の Org の設定で GitHub Actions に PR の作成を許可しておく必要があります（`default_workflow_permissions` は `read` のままでよい）。

- Gateway API の CRD（[gateway-api/](../manifests/infrastructure/networking/nginx-gateway-fabric/gateway-api/)）: NGINX Gateway Fabric が対応している版か確かめてからマージします。
- system-upgrade-controller の配布物（[system-upgrade/](../manifests/oci/platform/system-upgrade/)）: 同じ版の `crd.yaml` と `system-upgrade-controller.yaml` を置き換えます。OCI の system-upgrade-controller はマージ後すぐに新しい版になります。
- Harbor の chart（[harbor/vendor-charts/harbor/](../manifests/platform/harbor/vendor-charts/harbor/)）: 同じ版の chart を展開して置き換えます。描画結果の差分を確かめ、先に [DB のバックアップ](postgresql.md#バックアップ) を取ってからマージします。

## 追加したアプリの更新で見ること

Renovate の自動マージで入った更新も、反映後に次を確かめます。

| アプリ | 確かめること |
|---|---|
| Tuppr（`tuppr`） | `system-upgrade` の Pod が Ready、`kubectl get talosupgrade,kubernetesupgrade` が読める。`kubectl -n system-upgrade logs deployment/tuppr` にエラーがないか。CRD は chart と一緒に更新される |
| Argo Rollouts（`argo-rollouts` / `oci-argo-rollouts`） | controller の Pod が Ready、`kubectl -n sandbox get rollout`（OCI も）で既存の Rollout が AVAILABLE、新しい Pod が増えていないか。CRD は chart と一緒に更新される（`keepCRDs: true`） |
| Tetragon | `tetragon` namespace の DaemonSet が全ノードで Ready、operator が動く。`{namespace="tetragon", container="export-stdout"}` に exec / exit のイベントが続けて出る |
| Trivy Operator | `trivy-system` の operator と `trivy-server-0` が Ready、数分後に `kubectl -n sandbox get vulnerabilityreports` が更新される。スキャン Job の失敗は [障害対応](troubleshooting.md#trivy-operator) |
| trust-manager | `kubectl get bundle postgresql-ca` が `Synced True`、4 namespace の `postgresql-ca` がある。DB のアプリが接続できる |
| VPA | `vpa-vertical-pod-autoscaler-recommender` が Ready、`kubectl -n sandbox describe vpa api-hub` に `RecommendationProvided: True` |
| kube-bench | 手動で 1 回実行して FAIL 0 件（下記）。新しい CIS チェックが増えて FAIL するなら、`--skip` の理由を確かめて増やす |
| node-problem-detector | DaemonSet が全ノードで Ready、Node の `KernelDeadlock` / `ReadonlyFilesystem` が False |

```bash
# kube-bench を手動で 1 回
JOB="kube-bench-manual-$(date +%s)"
kubectl -n kube-system create job "$JOB" --from=cronjob/kube-bench
kubectl -n kube-system logs job/$JOB | grep -A4 'Summary total'
kubectl -n kube-system delete job $JOB
```

## PostgreSQL

**minor**: Renovate が `postgresql-cnpg` の `imageName` のタグを上げる PR を作ります。マージすると CNPG がレプリカ、primary の順に切り替え（`switchover`）、数十秒つながらなくなります。

```bash
kubectl -n database get cluster postgresql-cnpg
kubectl -n database exec postgresql-cnpg-1 -c postgres -- psql -U postgres -Atc 'show server_version'
```

**major**: データディレクトリに互換性がないため、Renovate の PR は承認制にしています。CNPG は `imageName` の major を上げると全インスタンスを止めて `pg_upgrade` でインプレース更新します。

1. [手動バックアップ](postgresql.md#バックアップ) を取り、成功を確かめる。
2. DB に書き込むものを止める（[復元](postgresql.md#復元) の 1 と同じ）。
3. `imageName` の major を上げて反映し、`kubectl -n database get cluster postgresql-cnpg` が Ready に戻るのを待つ。
4. 表と行数、アプリの動作を確かめて、止めたものを戻す。

Harbor の待機用 init container は引き続き公式の `postgres:<major>.<minor>` イメージを使います（Renovate の `PostgreSQL` の PR で上がります）。

## Harbor、RustFS の chart

RustFS の chart は同梱せず、ArgoCD が同期のたびに chart のリポジトリから取得します（`kustomize.buildOptions: --enable-helm`）。通常は Renovate の PR が自動でマージされます（major は手で）。手で上げるときの手順です。

1. `kustomization.yaml` の `helmCharts[].version` を上げる。
2. `kustomize build --enable-helm manifests/platform/rustfs` で描画し、前の版との差分を見る（取得した chart は `charts/` に置かれ、Git には入らない）。
3. 描画結果の差分では、特にpatch が当たっているか、`resources` が全コンテナに残っているか。
4. `make validate` を通し、PR にする。

RustFS は更新時に必ず止まります。

Harbor の chart は `manifests/platform/harbor/vendor-charts/harbor` に同梱し、同期のたびに外部から取得しません（取得失敗で Application が Unknown にならないように）。更新は [upstream-manifests.yml](../.github/workflows/upstream-manifests.yml) が PR を作ります。
描画結果の差分を確かめ、Harbor は DB の migration を伴うことがあるので、先に [DB のバックアップ](postgresql.md#バックアップ) を取ってからマージします。

## ArgoCD

Renovate が [upstream/kustomization.yaml](../manifests/platform/argocd-config/upstream/kustomization.yaml) の URL の版を上げる PR を作ります。minor・patch は自動でマージされます。
ArgoCD が自分自身を更新するので、bootstrap の再実行は要りません。
[platform-deploy.sh](../automation/platform/platform-deploy.sh) は同じファイルから版を読むため、別に直すところはありません。

`argocd-core` も `prune: true` です。新しい版で不要になったリソースは自動で消えます。CRD（Application、ApplicationSet、AppProject）は `argocd.argoproj.io/sync-options: Prune=false` を付けて残します。upstream が CRD を足したときは、消えないよう CI（gitops-check.py）が止めるので、同じ annotation を足します。

## アプリのリポジトリ

アプリのリポジトリには Mend Renovate の GitHub App が入っていて、共通の preset を参照します。

```json
{ "extends": ["github>home-lab-ksera/home-lab-k8s//.github/renovate/app"] }
```

[preset](../.github/renovate/app.json) は、週 1 回、major 以外をリポジトリごとに 1 つの PR にまとめ、PR の CI がすべて通れば Renovate 自身がマージします。
major は Dependency Dashboard で承認してから PR が作られ、手でマージします。
private のリポジトリは必須チェックを設定できず、GitHub の auto-merge では CI を待たずにマージされるので、Renovate 側でマージします（`platformAutomerge: false`）。
共通の publish workflow（`@main`）と Harbor の自作イメージは対象から外しています。
マージすると、通常の配布の流れでクラスタに出ます。

## Talos と Kubernetes

版は [talos-upgrade.yaml](../manifests/platform/tuppr/talos-upgrade.yaml) と [kubernetes-upgrade.yaml](../manifests/platform/tuppr/kubernetes-upgrade.yaml) の CR が正本です。
machine config の生成（`make phase2`）も同じ CR から読みます。

```mermaid
flowchart LR
  R[Renovate の PR<br/>TalosUpgrade / KubernetesUpgrade の CR] -->|マージ| M[main]
  M -->|ArgoCD が同期| C[Tuppr の CR]
  C -->|日曜 09:15〜12:15（Kubernetes は 09:45〜）| U[Tuppr が Talos → Kubernetes の順に更新]
```

### マージの前に見ること

- Talos のリリースノートで非互換な変更と、対応する Kubernetes の版を確かめます。
- Kubernetes は [CHANGELOG](https://github.com/kubernetes/kubernetes/tree/master/CHANGELOG) の Urgent Upgrade Notes と、削除される API を見ます。
- Cilium、NGINX Gateway Fabric、ArgoCD、metrics-server、kube-state-metrics が新しい版に対応しているか。
- minor・patch の PR は日曜の昼に作られ、CI が通ると自動でマージされて、その日のうちに始まります。ノードは 1 台ずつ drain・再起動します。時刻を選びたいときは PR の auto-merge を外します。

### 自動更新（Tuppr）

[manifests/platform/tuppr/](../manifests/platform/tuppr/) の `TalosUpgrade`（`cluster`）と `KubernetesUpgrade`（`kubernetes`）を、[Tuppr](../manifests/bootstrap/applications/infrastructure/tuppr.yaml) が日曜のメンテナンス時間に適用します（[日常運用](operations.md#メンテナンスの時間)）。

- **TalosUpgrade**: 日曜 09:15〜12:15 に開始可能。Tuppr が動いているノードを先頭に、1 台ずつ drain・再起動し、ノードが Ready に戻り Talos の MachineStatus と etcd の quorum が健全になってから次へ進みます。更新 Job は対象ノード以外で動きます。
- **KubernetesUpgrade**: 日曜 09:45〜12:15 に開始可能。TalosUpgrade と同時には走らず、Talos の完了後に実行します。
- 開始前に、ArgoCD の全 Application が Synced / Healthy であること（CR の `healthChecks`）を確認します。`health-gate: allow-progressing` の annotation がある Application は Progressing でも通します。満たない間は待ち、直れば自動で始まります。
- 版の後退や minor の飛び越しは、Tuppr の admission webhook が拒否します（Talos は対応表も確認）。
- メンテナンス時間は開始できる時間帯です。始まった更新は時間を過ぎても完了まで続きます。
- `TalosUpgrade` の pre-hook が、更新の前に control-plane（`192.168.122.10`）の etcd snapshot を NFS の PVC `system-upgrade/etcd-snapshots` に `/backup/etcd-snapshot.db` として保存します（最新 1 つ。前回の分は上書き）。pre-hook が失敗すると更新は始まらず `Failed` になります。
- 更新の間、ノードの drain・再起動で想定どおり鳴るアラート（`KubernetesNodeNotReady`、`KubeletVolumeScrapeUnavailable`、`KubernetesNodeDiskMetricsUnavailable`、`KubernetesDaemonSetUnavailable`、`kube-apiserver` の `EndpointProbeFailed`）は、Tuppr が Alertmanager の silence で止めます（最長 3 時間）。それ以外のアラートは通常どおり鳴ります。

```bash
kubectl get talosupgrade,kubernetesupgrade -w
kubectl describe talosupgrade cluster
kubectl describe kubernetesupgrade kubernetes
kubectl -n system-upgrade logs deployment/tuppr --tail=100
kubectl get nodes -o wide
```

**失敗したとき**: 状態が `Failed` で止まり、`TalosUpgradeFailed` / `TalosUpgradeNodeFailed` / `KubernetesUpgradeFailed` が通知します。
原因を確かめて直したあと、reset の annotation で最初からやり直します（Talos の失敗したノードは `talosctl --nodes <ip> rollback` で戻せます）。

```bash
kubectl annotate talosupgrade cluster tuppr.home-operations.com/reset="$(date +%s)"
kubectl annotate kubernetesupgrade kubernetes tuppr.home-operations.com/reset="$(date +%s)"
```

**止めたいとき**: suspend の annotation を付けます（controller ごと止めるなら `kubectl -n system-upgrade scale deployment/tuppr --replicas=0`）。

```bash
kubectl annotate talosupgrade cluster tuppr.home-operations.com/suspend="true"
kubectl annotate talosupgrade cluster tuppr.home-operations.com/suspend-
```

### 手で上げるとき

版を CR に書いて PR をマージします。すぐに適用したいときは、PR で `spec.maintenance.windows` を外してマージします（Tuppr がそのまま適用します）。
CR は ArgoCD が管理するため、手で `kubectl edit` しても戻ります。

- Talos の更新中、ノードは 1 台ずつ再起動します。control-plane の再起動中は API サーバーが短く止まります。
- 終わったら [日々の確認](operations.md#日々の確認) に加えて、URL、Harbor の pull、DB を使うアプリを確かめます。

## Talos のノードを直接見る

```bash
talosctl --nodes 192.168.122.10 health
talosctl --nodes 192.168.122.10 logs kubelet --tail 100
talosctl --nodes 192.168.122.10 services
talosctl --nodes 192.168.122.10 dmesg | tail
```
