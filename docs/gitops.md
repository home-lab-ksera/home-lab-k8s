# GitOps

クラスタ内のリソースは、このリポジトリの `main` を ArgoCD が同期して作ります。
[bootstrap-root](../manifests/bootstrap/app-of-apps.yaml) が 78 個の child Application を作り、各 Application が実際のリソースを管理します。

## マニフェストの配置

| ディレクトリ | 置くもの |
|---|---|
| [manifests/bootstrap/](../manifests/bootstrap/) | root と child Application の定義だけ。`core` / `infrastructure` / `platform` / `access` / `user-apps` に分ける |
| [manifests/core/](../manifests/core/) | Namespace、PriorityClass、StorageClass、namespace をまたぐ NetworkPolicy |
| [manifests/infrastructure/](../manifests/infrastructure/) | ネットワーク、証明書、ストレージの controller と設定 |
| [manifests/platform/](../manifests/platform/) | ArgoCD、ExternalSecret、Harbor、RustFS、PostgreSQL、監視、Reloader、Image Updater |
| [manifests/access/](../manifests/access/) | Gateway、DNS、基盤サービスの HTTPRoute |
| [manifests/apps/](../manifests/apps/) | アプリの workload と、そのアプリの HTTPRoute（`access.yaml`） |

管理対象かどうかは、ディレクトリの有無ではなく、Application の `source` から辿って判断します。

### 規約

- このリポジトリを参照する Application の `targetRevision` は `HEAD` にします（`main` と書くと CI が落ちます）。外部の Helm chart は版を固定します。
- アプリを足すときは `manifests/apps/<app>/` と `manifests/bootstrap/applications/user-apps/<app>-app.yaml` をセットで作り、
  同じディレクトリの `kustomization.yaml` に登録します（手順は [アプリ配布](app-delivery.md#アプリを追加する)）。
- アプリの HTTPRoute は `manifests/apps/<app>/access.yaml` に置き、アプリと同じ Application で管理します。
- Issuer と Certificate は [cert-manager/](../manifests/infrastructure/security/cert-manager/)、
  ExternalSecret は [external-secrets/](../manifests/platform/secrets/external-secrets/) に集めます。
- 自宅と OCI の両方で同じものを使うリソースは、その領域の `shared/` に置き、両方の kustomization から参照します
  （[core/shared](../manifests/core/shared/)、[platform/observability/shared](../manifests/platform/observability/shared/)、
  [infrastructure/security/cert-manager/shared](../manifests/infrastructure/security/cert-manager/shared/)、
  [platform/secrets/external-secrets/shared](../manifests/platform/secrets/external-secrets/shared/)）。
- 同じリソースを 2 つの Application から管理しません。`core/` に Application を置きません。
- スクリプトからの `kubectl apply` は bootstrap の最小限だけにします。
- Harbor と RustFS は Helm chart を Kustomize で包んでいます。描画には `kustomize build --enable-helm` が要ります。
- クラスタ全体に効くリソース（PriorityClass、StorageClass、CRD など）を新設するときは、定義だけを先にマージして反映を確認し、
  それを参照する変更は次の PR に分けます。Application 同士の同期順は保証されないためです。

## 変更の流れ

1. マニフェストを編集し、[検証](validation.md) を通す。
2. PR をマージする。GitHub の webhook で ArgoCD がすぐ同期します（下の「webhook」。届かないときは 5 分ごとの確認で同期）。
3. Application の状態と、実際の動作を確認する。

```bash
kubectl -n argocd get applications
kubectl -n argocd get application <app> \
  -o jsonpath='{.status.sync.revision}{"\n"}{.status.sync.status}{" / "}{.status.health.status}{"\n"}'
kubectl -n argocd describe application <app>
```

すぐ反映したいときは、ArgoCD の画面で Refresh するか、次を実行します。

```bash
kubectl -n argocd annotate application <app> argocd.argoproj.io/refresh=normal --overwrite
```

すべての Application は自動同期で、`selfHeal` が有効です。手で変えたリソースは元に戻ります。
緊急で手を入れたら、同じ内容をすぐ Git に反映します。

### 切り戻し

Git の変更を revert して同期を待ちます。ただし次の場合は、revert だけでは戻りません。

- DB の migration やデータ形式の変更を伴う場合（データは戻らない）。
- アプリのイメージ: `kustomization.yaml` の digest を revert しても、Image Updater が 2 分ほどで `latest` の digest に戻します
  （[イメージを戻す](app-delivery.md#イメージを戻す)）。
- Application を削除すると、配下のリソースも削除されます。PVC を含む場合は先にデータの扱いを決めます。

## Application 一覧

wave は root が Application を作る順番です。別の Application の中身が準備できたことまでは保証しません。
依存がある場合は、相手の controller が Ready になるまで同期が失敗して再試行されることがあります。

| Wave | Application | Project | Source | Namespace |
|---|---|---|---|---|
| 0 | argocd-projects | default | `platform/argocd-config`（`argocd-projects.yaml` のみ） | argocd |
| 1 | argocd-core | platform | `platform/argocd-config` | argocd |
| 1 | cilium | infrastructure | Helm `cilium`（values は `infrastructure/networking/cilium/values.yaml`。初回は Terraform が同じ版・values で適用） | kube-system |
| 1 | local-path-provisioner | infrastructure | `infrastructure/storage/local-path` | local-path-storage |
| 1 | nfs-subdir-external-provisioner | infrastructure | Helm `nfs-subdir-external-provisioner` | nfs-storage |
| 2 | core | core | `core` | （各リソースが指定） |
| 3 | metallb | infrastructure | Helm `metallb` | metallb-system |
| 3 | kubelet-csr-approver | infrastructure | Helm `kubelet-csr-approver` | kube-system |
| 3 | metrics-server | infrastructure | Helm `metrics-server` | kube-system |
| 3 | descheduler | infrastructure | Helm `descheduler`（CronJob） | kube-system |
| 3 | node-problem-detector | infrastructure | `infrastructure/node-health`（ノードの問題を Node condition にする） | kube-system |
| 3 | kube-bench | infrastructure | `infrastructure/security/kube-bench`（CIS ベンチマークの週次 CronJob） | kube-system |
| 3 | vpa | infrastructure | Helm `vertical-pod-autoscaler`（recommender だけ。requests の推奨値） | kube-system |
| 4 | metallb-config | infrastructure | `infrastructure/networking/metallb` | metallb-system |
| 5 | gateway-api | infrastructure | `infrastructure/networking/nginx-gateway-fabric/gateway-api` | nginx-gateway |
| 6 | nginx-gateway-fabric | infrastructure | Helm（OCI）`nginx-gateway-fabric` | nginx-gateway |
| 7 | cert-manager | infrastructure | Helm `cert-manager` | cert-manager |
| 7 | cert-manager-config | infrastructure | `infrastructure/security/cert-manager` | cert-manager |
| 7 | policy-controller | infrastructure | Helm `policy-controller`（Sigstore） | policy-controller |
| 7 | tetragon | infrastructure | Helm `tetragon`（eBPF の実行監視） | tetragon |
| 7 | external-secrets-operator | platform | Helm `external-secrets` | external-secrets-system |
| 7 | cloudnative-pg | platform | Helm `cloudnative-pg` | cnpg-system |
| 8 | policy-controller-config | infrastructure | `infrastructure/security/policy-controller` | policy-controller |
| 8 | trust-manager | infrastructure | Helm `trust-manager`（CA バンドルの配布） | cert-manager |
| 8 | gateway-shared | access | `access/gateway` | nginx-gateway |
| 8 | plugin-barman-cloud | platform | Helm `plugin-barman-cloud` | cnpg-system |
| 9 | config-secrets | platform | `platform/secrets/external-secrets` | external-secrets-system |
| 10 | reloader | platform | `platform/reloader` | kube-system |
| 10 | rustfs | platform | `platform/rustfs` | rustfs |
| 10 | shared-postgresql | platform | `platform/shared-postgresql` | database |
| 10 | tailscale-operator | infrastructure | Helm `tailscale-operator` | tailscale |
| 11 | harbor | platform | `platform/harbor` | harbor |
| 11 | image-updater | platform | Helm `argocd-image-updater` + `platform/ci-cd/image-updater` | argocd |
| 11 | argo-rollouts | platform | Helm `argo-rollouts`（段階リリースの controller。dashboard なし） | argo-rollouts |
| 11 | observability | platform | `platform/observability` | observability |
| 11 | sandbox-config | platform | `platform/shared-config/sandbox` | sandbox |
| 11 | tailscale-connector | infrastructure | `infrastructure/networking/tailscale-operator` | tailscale |
| 11 | tuppr | infrastructure | Helm（OCI）`tuppr`（Talos と Kubernetes の更新 controller） | system-upgrade |
| 12 | tuppr-config | infrastructure | `platform/tuppr`（Talos と Kubernetes の目標版。Tuppr が適用） | system-upgrade |
| 12 | api-hub、blog、cooklog、dashboard、hitomi、hitomi-pdf、home-camera、market-collector、nature-remo、portfolio、rsshub | apps | `apps/<app>` | sandbox |
| 12 | trivy-operator | infrastructure | Helm `trivy-operator`（sandbox のイメージの定期スキャン） | trivy-system |
| 12 | vpa-config | platform | `platform/vpa`（sandbox の Rollout の requests 推奨値を出す VPA） | sandbox |
| 13 | platform-access | access | `access/platform`（argocd / harbor / observability / rustfs の経路） | nginx-gateway |
| 14 | dns-core | access | `access/dns/core` | kube-system |
| 14 | dns-tailscale | access | `access/dns/tailscale` | tailscale |

OCI の k3s（クラスタ名 `oci`、Project `oci`）に配る Application です（`bootstrap/applications/oci/`）。
クラスタの登録は [argocd-register.sh](../automation/oci/argocd-register.sh) が作る Secret `argocd/cluster-oci` で、
API には egress の Service `argocd/oci-k8s-api`（Tailscale）を通って届きます。

| Wave | Application | Project | Source | Namespace |
|---|---|---|---|---|
| 1 | oci-cilium | oci | Helm `cilium`（values は `oci/infrastructure/cilium/values.yaml`。初回は `automation/oci/k3s-bootstrap.sh` が同じ版・values で適用） | kube-system |
| 2 | oci-coredns | oci | `oci/infrastructure/coredns` | kube-system |
| 2 | oci-external-secrets-operator | oci | Helm `external-secrets`（自宅と同じ版・values） | external-secrets-system |
| 3 | oci-secrets | oci | `platform/secrets/external-secrets/oci`（ESC の store と、OCI で使う ExternalSecret） | external-secrets-system |
| 4 | oci-tailscale-operator | oci | Helm `tailscale-operator`（proxy は `tag:oci-svc`） | tailscale |
| 5 | oci-observability | oci | `oci/observability`（設定は自宅と共有の `platform/observability/config`） | observability |
| 2 | oci-cert-manager | oci | Helm `cert-manager`（自宅と同じ版・values） | cert-manager |
| 3 | oci-cert-manager-config | oci | `oci/infrastructure/cert-manager`（自宅と同じ Issuer、`*.internal.qroksera.com`） | cert-manager |
| 4 | oci-policy-controller | oci | Helm `policy-controller`（自宅と同じ版・values） | policy-controller |
| 5 | oci-policy-controller-config | oci | `oci/infrastructure/security/policy-controller` | policy-controller |
| 4 | oci-nginx-gateway-fabric | oci | Helm `nginx-gateway-fabric`（data plane は tailnet の `oci-gateway`） | nginx-gateway |
| 6 | oci-access | oci | `oci/access`（Gateway と、Grafana・VMUI の経路、tailnet の Split DNS） | nginx-gateway |
| 13 | oci-relay | access | `access/oci-relay`（自宅の Gateway から OCI のアプリへの中継。今は rsshub） | sandbox |
| 5 | oci-external-dns | oci | Helm `external-dns`（Gateway public の HTTPRoute から Cloudflare に公開の名前を作る。upsert-only） | external-dns |
| 3 | oci-core | oci | `oci/core`（sandbox の NetworkPolicy、基盤の外向きの CiliumNetworkPolicy、ノードの host firewall） | sandbox |
| 3 | oci-system-upgrade | oci | `oci/platform/system-upgrade`（system-upgrade-controller と k3s の Plan） | system-upgrade |
| 5 | oci-kured | oci | Helm `kured`（ノードの OS の再起動。日曜 04:00〜06:00 JST に 1 台ずつ drain して再起動） | kube-system |
| 3 | oci-cooklog-backup | oci | `oci/platform/cooklog-backup`（レシピの DB を月 1 回 Object Storage へ） | sandbox |
| 4 | oci-arc-controller | oci | Helm `gha-runner-scale-set-controller`（GitHub Actions の runner の controller。release 名 `arc`） | arc-systems |
| 5 | oci-arc-runners | oci | Helm `gha-runner-scale-set`（Org の runner `oci-arm64`。同時に 1 つ） | arc-runners |
| 4 | oci-buildkit | oci | `oci/platform/buildkit`（rootless の buildkitd と、runner・buildkitd の通信の制限） | buildkit |
| 5 | oci-argo-rollouts | oci | Helm `argo-rollouts`（段階リリースの controller。dashboard なし） | argo-rollouts |
| 4 | oci-home-services | oci | `oci/platform/home-services`（自宅の PostgreSQL・api-hub を同じ名前で使う Service と、DB の接続情報） | sandbox |

Source の列は `manifests/` からの相対パスです。定義は [bootstrap/applications/](../manifests/bootstrap/applications/) にあり、Helm chart の版もそこに書いてあります。

- すべての Application が `prune: true` です。upstream から消えたリソースは自動で消えます。`argocd-core` の CRD は消すと全 Application が消えるため、`argocd.argoproj.io/sync-options: Prune=false` を付けて残します。
- `argocd-projects` と `argocd-core` は同じディレクトリを見ます。前者は AppProject のファイルだけを、後者は Kustomize で本体と設定を描画します。
- `platform-access` は基盤の HTTPRoute のほかに、ノードの `/etc/hosts` を直す DaemonSet を持ちます（[Harbor とノードの名前解決](access.md#harbor-とノードの名前解決)）。

### 依存の向き

```mermaid
flowchart LR
  ESO[external-secrets-operator] --> Secrets[config-secrets]
  Secrets --> Cert[wildcard 証明書]
  Secrets --> PG[shared-postgresql]
  Secrets --> Harbor[harbor]
  CM[cert-manager-config] --> PG
  PG --> Harbor
  Harbor --> Apps[apps: イメージの pull]
  Secrets --> Apps
  PG --> Apps
  Cert --> GW[gateway-shared]
  GW --> Routes[HTTPRoute]
```

Harbor が止まっていても、ノードにイメージが残っていればアプリは起動します（`imagePullPolicy: IfNotPresent`）。

## ArgoCD 自身

- 本体は [upstream の install.yaml](../manifests/platform/argocd-config/upstream/kustomization.yaml) を版固定で取り込み、
  [argocd-config/](../manifests/platform/argocd-config/) の patch で設定します。版を上げるのに bootstrap の再実行は要りません。
- ApplicationSet controller は配備していません。Dex は GitHub ログインのために残しています。
- TLS は Gateway で終端するため、server は `server.insecure` で動かします。
- AppProject は `core` / `infrastructure` / `platform` / `access` / `apps` の 5 つで、デプロイ先の namespace を絞っています。
  新しい namespace に置くときは [argocd-projects.yaml](../manifests/platform/argocd-config/argocd-projects.yaml) の destination も足します。

### 通知

[argocd-notifications.yaml](../manifests/platform/argocd-config/argocd-notifications.yaml) の設定で、Slack へ即時に通知します。

| 通知 | 対象 |
|---|---|
| 同期の失敗、Degraded になった（同じ revision につき 1 回） | 全 Project（基盤を含む）。Renovate の自動マージで壊れたものに、朝のまとめを待たずに気づくため |
| 同期して Healthy になった | `apps` Project だけ |

購読は [argocd-projects.yaml](../manifests/platform/argocd-config/argocd-projects.yaml) の AppProject の annotation です。
通知の revision はこのリポジトリの commit で、アプリのソースの commit ではありません。
続いている異常は [監視のアラート](observability.md#アラート) が扱います。

```bash
kubectl -n argocd logs deployment/argocd-notifications-controller --since=10m
```

## webhook

`home-lab-k8s` への push（PR のマージ、Image Updater の書き戻し）は、GitHub の webhook で ArgoCD に届き、すぐ同期が始まります。

```text
GitHub → Cloudflare（argocd-webhook.qroksera.com）→ OCI の Gateway public（POST /api/webhook だけ）→ tailnet → 自宅の argocd-server:8080
```

| もの | 場所 |
|---|---|
| OCI の経路（listener、HTTPRoute、自宅の proxy の IP を指す EndpointSlice） | [oci/access/public](../manifests/oci/access/public/argocd-webhook.yaml) |
| 自宅の受け口（argocd-server の 8080 を tailnet の `home-argocd-webhook` に出す） | [argocd-config/webhook-tailnet.yaml](../manifests/platform/argocd-config/webhook-tailnet.yaml) |
| 署名の鍵（`argocd-secret` の `webhook.github.secret`。ESO が 1 度だけ生成） | [argocd-webhook-secret.yaml](../manifests/platform/secrets/external-secrets/argocd/argocd-webhook-secret.yaml) |
| GitHub の webhook（`push` だけ、JSON、同じ鍵） | `home-lab-k8s` の Settings → Webhooks（Git の外） |

- ArgoCD は署名を確かめ、合わない要求を捨てます。Internet に出ているのは `POST /api/webhook` だけで、Cloudflare のクライアント証明書（[アクセス経路](access.md#cloudflare-以外からの接続を断るauthenticated-origin-pulls)）を持たない接続は Gateway が断ります。
- webhook が届かなくても、5 分ごとの確認（`timeout.reconciliation`）で同期します。GitHub の webhook の画面の Recent Deliveries で失敗が見えます。
- 自宅の ArgoCD を作り直して鍵が変わったら、GitHub の webhook の secret も合わせます。

```bash
kubectl -n argocd get secret argocd-secret -o jsonpath='{.data.webhook\.github\.secret}' | base64 -d \
  | gh api -X PATCH repos/home-lab-ksera/home-lab-k8s/hooks/<id>/config -F secret=@-
```

