# 全体構成

1 台の Ubuntu ホスト上に libvirt の VM を 2 台立て、Talos Linux の Kubernetes クラスタを ArgoCD で管理しています。
VM の準備は Terraform とスクリプト、ノードの設定は Talos の machine config、クラスタ内のリソースはすべて GitOps です。

```mermaid
flowchart TD
  Host[Ubuntu ホスト / KVM / NFS] --> VM[VM 2 台: control-plane + worker]
  VM --> K8s[Talos クラスタ / Cilium]
  K8s --> Argo[ArgoCD: bootstrap-root]
  Argo --> Infra[infrastructure: ストレージ / MetalLB / Gateway / cert-manager / Tailscale]
  Argo --> Platform[platform: ESO / Harbor / RustFS / PostgreSQL / 監視]
  Argo --> Access[access: Gateway / DNS / 基盤の経路]
  Argo --> Apps[apps: 11 アプリ]
```

OCI の Always Free にも k3s のクラスタがあり、同じ ArgoCD が管理します。監視の本体、rsshub・market-collector・hitomi・blog、
Internet 向けの入口は OCI にあります（[OCI のクラスタ](oci.md)）。このページは自宅のクラスタの構成です。
2 つのクラスタとその間のつながりは [cluster-diagram.html](../cluster-diagram.html) に 1 枚にまとめています（構成を変えたら直す）。

## ノードとネットワーク

| 対象 | 値 |
|---|---|
| ホスト | `ksera-T100`、LAN `192.168.10.11`、VM 側 `192.168.122.1`（libvirt の default ネットワーク） |
| control-plane | `k8s-control-plane` / `192.168.122.10`。taint なしでアプリの Pod も受ける |
| worker | `k8s-worker2` / `192.168.122.12`。local-path の PV はこのノードに固定される |
| Pod / Service CIDR | `10.244.0.0/16` / `10.96.0.0/12` |
| MetalLB（L2） | `192.168.122.100-192.168.122.150` |
| 共有 Gateway | `192.168.122.100`（HTTP 80 / HTTPS 443） |
| Split DNS | `192.168.122.101`（`internal.qroksera.com`） |
| NFS | `192.168.122.1:/mnt/k8s-storage/nfs-share` |

CNI は Cilium です。kube-proxy は置かず、Service の転送と NetworkPolicy も Cilium（eBPF）が行います（[NetworkPolicy](network-policy.md)）。
VM のサイズやノード個別の設定は [ホストとノード](nodes.md) を参照してください。

## 入口

Internet に公開している経路はありません。利用者は LAN または Tailscale から共有 Gateway に届きます。

- Tailnet の端末は、クラスタ内の subnet router が広告する `192.168.122.0/24` を経由します。
- アプリリポジトリの CI（GitHub-hosted runner）は、Tailscale で Harbor にだけ届きます。
- すべての URL は `https://<名前>.internal.qroksera.com` で、wildcard 証明書 1 枚を使います。

詳細は [アクセス経路](access.md) です。

## コンポーネント

| 領域 | 構成 |
|---|---|
| GitOps | ArgoCD（本体と設定も自己管理）、GitHub ログイン（Dex）、Image Updater |
| 認証情報 | External Secrets Operator → Pulumi ESC |
| ネットワーク | MetalLB、NGINX Gateway Fabric、cert-manager（Let's Encrypt DNS-01 / Cloudflare）、Tailscale Operator、Cilium（CNI・Service の転送・NetworkPolicy） |
| ストレージ | local-path（ノードのディスク）、NFS subdir provisioner（ホストの HDD） |
| レジストリ | Harbor（自作イメージの保管。Trivy は無効） |
| データ | RustFS（S3 互換）、PostgreSQL（CloudNativePG の 2 インスタンス） |
| 監視 | 送り手だけ（vmagent、Alloy、kube-state-metrics、metrics-server）。保存・通知・画面（VictoriaMetrics、vmalert、Alertmanager、Loki、Grafana）は OCI（[監視](observability.md)） |
| セキュリティ | Talos の `ImageVerificationConfig`（自作イメージの署名検証）、Talos の ingress firewall（ノードへの受信制限）、Tetragon（eBPF の実行監視）、Trivy Operator（自宅と OCI の sandbox のイメージの定期スキャン）、kube-bench（週次の CIS ベンチマーク）、node-problem-detector（ノードの問題） |
| ノード | Talos Linux（不変の OS。machine config で設定し、`talosctl` で操作する）、kubelet-csr-approver |
| 更新 | Tuppr（Talos と Kubernetes の更新を CR で宣言し、ノードを 1 台ずつ drain・再起動する） |
| 補助 | Reloader（Secret / ConfigMap の変更で Pod を再起動）、descheduler（drain で偏った Pod を戻す）、trust-manager（CA バンドルの配布）、VPA recommender（requests の推奨値）、Argo Rollouts（段階リリース） |

アプリは api-hub、blog、cooklog、dashboard、hitomi、hitomi-pdf、home-camera、market-collector、nature-remo、portfolio、rsshub の 11 個で、
すべて `sandbox` namespace に置きます。役割は [アプリ一覧](apps.md) を参照してください。

## Namespace

| Namespace | 中身 | Pod Security（enforce） |
|---|---|---|
| `argocd` | ArgoCD、Image Updater | baseline |
| `cert-manager` / `external-secrets-system` | 証明書、Secret 同期 | baseline |
| `nginx-gateway` / `metallb-system` / `tailscale` / `kube-system` / `node-logs` / `tetragon` | Gateway、LB、subnet router と Split DNS、システム、Talos のログと監査ログを集める `alloy-node`、eBPF の実行監視（`tetragon`） | privileged |
| `nfs-storage` / `local-path-storage` | ストレージ provisioner | baseline（local-path は定義なし） |
| `harbor` / `rustfs` / `database` / `observability` / `trivy-system` / `argo-rollouts` | 基盤サービス、イメージの定期スキャン、段階リリースの controller | baseline |
| `cnpg-system` | CloudNativePG の operator と Barman Cloud Plugin（PostgreSQL の管理） | baseline |
| `system-upgrade` | Tuppr（Talos と Kubernetes の更新 controller） | baseline |
| `sandbox` | 全アプリ | restricted |

定義は [namespaces.yaml](../manifests/core/namespaces.yaml) です。
OCI の k3s の `sandbox` も restricted で、Selenium の sidecar を使う `hitomi-monitor` だけを `sandbox-browser`（baseline）に置きます（[アプリ一覧](apps.md#hitomi)）。

## 冗長性

冗長化はしていません。ホスト、control-plane、NFS、各サービス（replica 1）のどれが止まっても、その機能は止まります。
停止は許容する前提で、[デッドマンスイッチ](observability.md#通知) がクラスタ全体の停止を外から知らせます。
データの保護は「消えても取り直せるか」で決めており、別媒体へのバックアップはありません（[ストレージ](storage.md#データの保護)）。

## リポジトリの外にある設定

次のものは Git の YAML だけでは復元できません。作り直すときは [構築と再構築](bootstrap.md#リポジトリの外で用意するもの) を見てください。

- Pulumi ESC の値（すべての Secret の元）
- Cloudflare の API token と DNS ゾーン（証明書の DNS-01 用）
- Tailscale の OAuth クライアント、Split DNS の設定、CI 用の trust credential
- GitHub の OAuth App（ArgoCD ログイン）、Deploy Key（Image Updater）、Actions の Secret、webhook（ArgoCD の同期）、GitHub App（OCI の arm64 の runner）
- Cloudflare の SSL の設定（Full (strict)）と Authenticated Origin Pulls のクライアント証明書
- Harbor の project・Robot Account・保持ルール・GC（Harbor の DB に保存。DB の dump に含まれる）
- ホストの OS 設定（NFS export、ufw のルール、node_exporter）
- NFS 上のデータと PostgreSQL のデータ（local-path の 2 台。バックアップは RustFS）
