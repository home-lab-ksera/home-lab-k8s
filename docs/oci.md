# OCI のクラスタ

OCI（ap-tokyo-1）の Always Free の A1 2 台に、k3s のクラスタを置いています（AMD Micro 2 台は k3s に入れず、1 台を見張り番に使います）。自宅の ArgoCD が、自宅のクラスタと一緒に管理します。
置き場所は「どこに縛られているか」で決めています。LAN の機器と大きなデータに縛られるもの（カメラ、Remo、NFS・RustFS、PostgreSQL、Harbor）は自宅に、
自宅が止まっても動いていてほしいものと外向きのものは OCI に置きます。

| OCI に置いているもの | 文書 |
|---|---|
| 監視の本体（VictoriaMetrics、vmalert、Alertmanager、Loki、Grafana）と外からの外形監視（blackbox exporter） | [監視](observability.md) |
| rsshub、market-collector、hitomi、blog | [アプリ一覧](apps.md) |
| GitHub Actions の self-hosted runner（arm64、`oci-arm64`）と buildkitd | [アプリ配布](app-delivery.md#arm64-のビルド) |
| Internet 向けの入口（`blog.qroksera.com`、GitHub の webhook の `argocd-webhook.qroksera.com`） | [アクセス経路](access.md#internet-への公開) |
| レシピ（cooklog の DB）の月 1 回のバックアップ | [PostgreSQL](postgresql.md#レシピの-oci-へのバックアップ) |
| AMD Micro の見張り番（k3s の外）と APM Synthetic の外形監視 | [監視](observability.md#外から) |
| 自作イメージの署名検証（policy-controller。自宅は Talos の `ImageVerificationConfig`） | [アプリ配布](app-delivery.md#イメージの署名と検証) |

## 構成

- A1 2 台（各 1 OCPU / 6GB、Ubuntu 24.04、arm64）と AMD E2 Micro 2 台（各 1/8 OCPU / 1GB）。Always Free の枠を使い切っているので、シェイプも VM もボリュームも足しません
- k3s（server `always-free-vm-a1-1` / agent `always-free-vm-a1-2`）。flannel・kube-proxy・traefik・servicelb は無効、`secrets-encryption` は有効
- AMD Micro の `always-free-vm-amd-1`（10.20.1.6）は k3s に入れず、k3s の外の見張り番を動かします（[監視](observability.md#外から)）。`always-free-vm-amd-2` は予備です。公開 IP の 22 は閉じているので、tailnet の A1 を踏み台にして private IP へ SSH します
- CNI は自宅と同じ Cilium。OCI の VCN は VNIC 以外の IP を通さないので、Pod 同士は VXLAN です
- 自作のイメージは arm64 も公開しています（[アプリ配布](app-delivery.md) の `platforms`）
- ノードは tailnet の `oci-k8s-1` / `oci-k8s-2`（`tag:oci-k8s`）。SSH と kubectl は tailnet から入ります（公開 IP の 22 は閉じています）
- ArgoCD ではクラスタ名 `oci`、Project `oci`。Application は `oci-` で始まる名前と、destination が `oci` のアプリです（[GitOps](gitops.md#application-一覧)）
- ノード同士でイメージを融通します（k3s の embedded registry。中身は Spegel）。対象は Harbor・docker.io・quay.io・ghcr.io・registry.k8s.io で、
  片方のノードにあるイメージは、自宅（Harbor）や元のレジストリに届かなくてももう一方が pull できます。
  ノードの `/etc/rancher/k3s/registries.yaml` と server の `embedded-registry: true` は `k3s-bootstrap.sh` が書きます。ノード同士は同じサブネットの 5001 と 6443 で話します
- k3s は system-upgrade-controller が上げます。OS の再起動は kured が日曜の朝に 1 台ずつ行います（[更新](updates.md)）。server（a1-1）の再起動中の数分は、API・監視・blog が止まります
- ノードの kubelet は image GC を 65% で開始して 55% まで削除します（kubelet の imagefs はルートディスク全体を見る）。
  a1-2 は buildkit のキャッシュ（最大 10GB）と 48GB のディスクを分け合うため、自宅の 70% / 60% より低くしています。
  `k3s-bootstrap.sh` が `/etc/rancher/k3s/config.yaml` の `kubelet-arg` に書きます

## つなぎ方

自宅と OCI は Tailscale でつないでいます。許可は [tailscale/policy.hujson](../tailscale/policy.hujson) です。

| 通信 | 方法 |
|---|---|
| 自宅の ArgoCD → OCI の API | egress `argocd/oci-k8s-api`（`tag:k8s-egress`） |
| OCI のアプリ → 自宅の PostgreSQL・api-hub | 自宅の Service を tailnet に出し（`home-postgresql` / `home-api-hub`、`tag:home-svc`）、OCI に同じ名前の Service（`database/postgresql`、`sandbox/api-hub`）を置く（[home-services](../manifests/oci/platform/home-services/manifest.yaml)）。接続先と PostgreSQL の証明書の名前がそのまま使える |
| OCI のノード → Harbor | tailnet の subnet route と Split DNS |
| 自宅の vmagent・Alloy → OCI の VictoriaMetrics・Loki | egress `observability/oci-victoria-metrics`・`oci-loki` |
| 自宅の Tuppr → OCI の Alertmanager（Talos 更新中の silence） | egress `observability/oci-alertmanager`（`tag:k8s-egress`）→ tailnet の `oci-alertmanager`（`tag:oci-svc`） |
| 利用者 → OCI の Grafana・VMUI・RSSHub・blog | OCI の Gateway（tailnet の `oci-gateway`）。自宅の Gateway からも中継する（[oci-relay](../manifests/access/oci-relay/)） |
| OCI の Pod → `*.internal.qroksera.com` | OCI の CoreDNS が OCI の Split DNS（`oci-dns`）に聞く。OCI のものは OCI の Gateway、ほかは自宅の Split DNS を答える |

Tailscale operator の proxy（egress と、tailnet に出した Service）と Gateway の入口は、Cilium がクラスタの中で直接転送します。

## 作り直す

1. OCI のリソースは `oci-always-free`（作業 PC のローカル、Git 管理外）が作ります。
2. A1 を tailnet に参加させます。認証キーは管理画面で `tag:oci-k8s`・**Pre-approved** で作り、各ノードで `tailscale up --auth-key=... --advertise-tags=tag:oci-k8s --hostname=oci-k8s-<n> --accept-routes --accept-dns` を実行します。
3. 作業 PC から次を順に実行します（どれも何度実行してもよい）。
   ```bash
   automation/oci/k3s-bootstrap.sh                                  # k3s と Cilium、ノードの iptables
   KUBECTL=<自宅の kubectl> automation/oci/secrets-bootstrap.sh     # ESC の token、grafana-admin、PostgreSQL の CA を写す
   KUBECTL=<自宅の kubectl> automation/oci/argocd-register.sh       # ArgoCD にクラスタ oci を登録
   ```
4. あとは自宅の ArgoCD が `oci-` の Application を同期します。
5. tailnet の IP が変わったものを直します（下の表）。tailnet の Split DNS（管理画面）には `oci-dns` の IP を足します。

### 作り直すと変わる値

Tailscale operator が割り当てた tailnet の IP などを、マニフェストに直接書いています。proxy の状態（Secret）が残る限り変わりませんが、作り直したら確かめます。

| 値 | 書いている場所 | 確かめ方 |
|---|---|---|
| OCI の Gateway（`oci-gateway`） | [oci/access/dns](../manifests/oci/access/dns/manifest.yaml) の `hosts` | `scripts/oci-kube.sh -n nginx-gateway get svc nginx-gateway-nginx` |
| OCI の Split DNS（`oci-dns`） | [coredns-custom](../manifests/oci/infrastructure/coredns/coredns-custom.yaml) の `forward`、tailnet の Split DNS（管理画面） | `scripts/oci-kube.sh -n tailscale get svc oci-split-dns` |
| 自宅の PostgreSQL・api-hub の proxy | [home-services](../manifests/oci/platform/home-services/manifest.yaml) の EndpointSlice、[sandbox-networkpolicies](../manifests/oci/core/sandbox-networkpolicies.yaml)・[sandbox-browser-networkpolicies](../manifests/oci/core/sandbox-browser-networkpolicies.yaml) の `cidr`、[network-policy](network-policy.md) と `automation/tests/setup/test_oci_networkpolicies.py` の IP | `kubectl -n tailscale exec <ts-postgresql-…> -- tailscale ip -4`（api-hub も同様） |
| 自宅の ArgoCD の webhook の受け口の proxy | [public/argocd-webhook.yaml](../manifests/oci/access/public/argocd-webhook.yaml) の EndpointSlice | `kubectl -n tailscale exec <ts-argocd-server-webhook-…> -- tailscale ip -4` |
| oci-k8s-1 の private IP と公開 IP | [public/gateway.yaml](../manifests/oci/access/public/gateway.yaml)（externalIPs と external-dns の target）、[Cilium の values](../manifests/oci/infrastructure/cilium/values.yaml)（`k8sServiceHost`） | `oci_rest.py` で VNIC を引く |

### 自宅のクラスタを作り直したとき

自宅のクラスタ（Talos の VM）を作り直すと、tailnet の IP と PostgreSQL の CA が変わります。OCI 側で次をやり直します。

- 自宅の `home-postgresql` / `home-api-hub` の proxy の tailnet IP を確かめ、[home-services](../manifests/oci/platform/home-services/manifest.yaml) の EndpointSlice、[sandbox-networkpolicies](../manifests/oci/core/sandbox-networkpolicies.yaml)・[sandbox-browser-networkpolicies](../manifests/oci/core/sandbox-browser-networkpolicies.yaml) の `cidr`、`automation/tests/setup/test_oci_networkpolicies.py`、[network-policy](network-policy.md) を新しい IP にします。古いままだと OCI のアプリが `pool timed out while waiting for an open connection` で失敗します。
- 自宅の `home-argocd-webhook` の proxy の tailnet IP を確かめ、[argocd-webhook.yaml](../manifests/oci/access/public/argocd-webhook.yaml) の EndpointSlice を新しい IP にします。古いままだと GitHub の webhook が届かず、ArgoCD の同期が定期確認（5 分）まで遅れます。
- 作業 PC から `KUBECTL=<自宅の kubectl> automation/oci/secrets-bootstrap.sh` を実行し、新しい `postgresql-ca` を OCI の `sandbox`・`sandbox-browser`・`observability` に写します。古いままだと `invalid peer certificate: BadSignature` で失敗します（Grafana は再起動して読み直します）。

## リポジトリの外にある設定

- OCI の security list `always-free-public-security`: 同じサブネット（`10.20.1.0/24`）からの全通信、Cloudflare の IPv4 の範囲からの 443。80 と 22 は開けていません
- ノードの iptables（`/etc/iptables/rules.v4`）: `10.20.1.0/24` と Pod（`10.42.0.0/16`）からの受信の許可（`k3s-bootstrap.sh` が入れる）
- `/etc/default/tailscaled` の `TS_DEBUG_DISABLE_SRC_VALID_MARK=true`（`k3s-bootstrap.sh` が入れる）。tailscaled が `src_valid_mark=1` にすると Cilium の DNS proxy が答えなくなり、DNS のルールや `toFQDNs` のある Pod が名前を引けなくなる
- Object Storage のバケット `cooklog-backup`（365 日で消すライフサイクル）、動的グループ `oci-k8s-nodes`（A1 の 2 台の instance.id。作り直したら直す）、ポリシー `cooklog-backup`（そのバケットへの新規作成・一覧・読み取りだけ。読み取りは復元訓練が使う）
- APM ドメイン `always-free-apm` の Synthetic モニター `outside-blog-public` / `outside-argocd-webhook` とアラーム `apm-outside-blog-public` / `apm-outside-argocd-webhook`、Notifications のトピック `always-free-notifications` とメール購読（確認待ち）
- tailnet の Split DNS の `oci-dns`、Cloudflare のゾーンの SSL の設定
- Secret のうち Git と ESC に無いもの: `argocd/cluster-oci`、OCI の `pulumi-esc-token`・`grafana-admin`・`postgresql-ca`（[Secret 管理](secrets.md)）

## 知っておくこと

- OCI の通信の制限（`oci/core`）とノードの host firewall は、拒否を有効にしています（[NetworkPolicy](network-policy.md)）
- Always Free の課金を超えないよう、OCI の予算アラートを置いています（Git の外）
