# アクセス経路

自宅のクラスタには、Internet に公開している経路はありません。入口は共有 Gateway（`192.168.122.100`）の 1 つで、LAN か Tailscale から届きます。
Internet に出しているのは、OCI の k3s の `blog.qroksera.com` と ArgoCD の webhook の受け口だけです（下の「Internet への公開」）。

```mermaid
flowchart LR
  Client[LAN / Tailnet の端末] -. 名前解決 .-> SDNS[Split DNS 192.168.122.101]
  Client --> GW[共有 Gateway 192.168.122.100:443]
  CI[アプリの CI] -->|Tailscale| GW
  Node[ノードの containerd] -->|/etc/hosts| GW
  Pod[クラスタ内の Pod] -. CoreDNS .-> GW
  GW --> Route[HTTPRoute] --> Svc[Service / Pod]
```

## URL

すべて `https://<名前>.internal.qroksera.com` です。

| 名前 | 宛先 | 備考 |
|---|---|---|
| `argocd` | ArgoCD | GitHub でログイン（パスワードのログインは無効。`admin.enabled: "false"`） |
| `harbor` | Harbor | イメージの push / pull もこの名前 |
| `grafana` | Grafana | |
| `observability` | VictoriaMetrics | VMUI は `/vmui/` |
| `rustfs` | RustFS のコンソール（9001） | |
| `s3` | RustFS の S3（9000） | `pdfs/hitomi/`、`pdfs/videos/`、`home-camera-recordings/` の GET / HEAD / OPTIONS だけ |
| `api-hub` | api-hub | dashboard が使う読み取りと通知の確認・再試行の経路だけ（下記） |
| `dashboard` | dashboard、media API（`/media/`）、nature-remo（`/remo/api/`）、cooklog（`/cook/api/`）、portfolio（`/portfolio/api/`） | `/remo/api/` は送信元を制限（下記） |
| `blog` / `rsshub` | 各アプリ | |

認証を持つのは ArgoCD、Harbor、Grafana、RustFS のコンソールだけです。ほかのアプリに利用者認証はなく、
「LAN と tailnet にいる端末は信頼する」前提です。そのため、次の 3 つは経路側で絞っています。

- **api-hub**: Gateway に通すのは `/health`、`/s3/list_objects_v2`、`/s3/browser_get_object`、`/s3/browser_open`、`/s3/preview/` と、
  通知の確認・再試行の `GET /notifications`、`GET /notifications/`（`{id}` の状態）、`POST /notifications/{id}/retry` だけです。
  `POST /notifications`（新規作成）・更新・削除・Slack の API は、クラスタ内の `api-hub.sandbox.svc:3000` からしか呼べません。
  通知の一覧と再試行は、ブラウザーからは dashboard の Origin だけが使えます（api-hub の guard と CORS）。
- **s3**: 上の表のパスの読み取りだけを通します。書き込みと bucket の一覧は通しません。
  ブラウザーは api-hub が発行した署名付き URL で PDF や動画を直接取得します。
- **nature-remo**: dashboard の `/remo/api/`（nature-remo の `/api/` に書き換え）に、NGINX Gateway Fabric の AccessPolicy で、LAN（`192.168.10.0/24`）、ノード（`192.168.122.0/24`）、
  Pod と subnet router（`10.244.0.0/16`）、tailnet（`100.64.0.0/10`）以外を 403 にします。
  Gateway の `externalTrafficPolicy: Local` で送信元 IP が保たれることが前提です。前段にプロキシや SNAT を足すときは見直します。

## Gateway

[gateway.yaml](../manifests/access/gateway/gateway.yaml) の listener は 2 つです。

| listener | 用途 |
|---|---|
| `http`（80） | HTTPS へのリダイレクト |
| `https-internal`（443、`*.internal.qroksera.com`） | すべての経路。証明書は wildcard 1 枚 |

Route を置ける namespace は `argocd`・`harbor`・`observability`・`rustfs`・`sandbox` に限っています。
Harbor の Route には、イメージの push のために本文サイズの上限を外す ClientSettingsPolicy を付けています。

## DNS

同じ hosts の一覧を 2 か所に持ちます。名前を足すときは両方に書きます。

| 利用者 | 解決する場所 |
|---|---|
| クラスタ内の Pod | [CoreDNS の ConfigMap](../manifests/access/dns/core/coredns-configmap.yaml) の `hosts` |
| LAN / tailnet の端末 | [Split DNS](../manifests/access/dns/tailscale/manifest.yaml)（`192.168.122.101`、ゾーン `internal.qroksera.com`） |
| ノード（containerd、kubelet） | `/etc/hosts`（Harbor だけ。下記） |

tailnet 側では、`internal.qroksera.com` の Split DNS を、OCI の DNS（tailnet の `oci-dns`）と `192.168.122.101` の 2 つに向けています（Tailscale の管理画面の設定）。
順番は無く、先に返った答えが使われます。OCI に置いたものはどちらの答えでも開け（自宅の Gateway からは OCI へ中継）、自宅が止まると OCI の DNS だけが答えます。
OCI の DNS（[oci/access/dns](../manifests/oci/access/dns/manifest.yaml)）は、OCI に置いたもの（`grafana`、`observability`）を OCI の Gateway（tailnet の `oci-gateway`）で答え、
それ以外は `192.168.122.101` に聞きます。自宅が止まっても、OCI に置いたものは今と同じ URL で開けます。
OCI に置いた URL を足すときは、OCI の DNS の `hosts` にも書きます（自宅の 2 か所は自宅の Gateway のまま。自宅の Gateway から OCI へ中継する）。
LAN の端末で使う場合も、このゾーンを `.101` に転送する設定が要ります。

```bash
dig @192.168.122.101 blog.internal.qroksera.com A +short
```

### Harbor とノードの名前解決

ノードはクラスタ内の DNS を使わないため、`platform-access` の DaemonSet
[harbor-node-hosts](../manifests/access/harbor/node-hosts.yaml) が各ノードの `/etc/hosts` に
`192.168.122.100 harbor.internal.qroksera.com` を書き、60 秒ごとに直します。containerd の設定変更や再起動は要りません。

DaemonSet を消しても `/etc/hosts` の行は残ります。やめるときは `# managed: harbor-node-hosts` の行を全ノードで消します。

## TLS

[cert-manager の設定](../manifests/infrastructure/security/cert-manager/) が、Let's Encrypt の DNS-01（Cloudflare）で
`*.internal.qroksera.com` の証明書を 1 枚発行し、`nginx-gateway/wildcard-internal-tls` に置きます。
公開 CA の証明書なので、端末に独自 CA を入れる必要はありません。
更新は期限の 30 日前に自動で行われ、失敗が続くと `CertificateNotReady` と `EndpointCertificateExpiring` が通知します。

PostgreSQL 用のクラスタ内 CA は別です（[PostgreSQL](postgresql.md#証明書)）。

## Tailnet

- クラスタ内の Connector（[connector.yaml](../manifests/infrastructure/networking/tailscale-operator/connector.yaml)）が
  subnet router として `192.168.122.0/24` を広告します。
- ACL の正本は [tailscale/policy.hujson](../tailscale/policy.hujson) です。
  [tailscale-policy.yml](../.github/workflows/tailscale-policy.yml) が PR で構文と `tests` を検証し、`main` への push で適用します。
  管理画面で直接編集しても、次の適用で上書きされます。

許可している通信は次のとおりです。

| 送信元 | 宛先 |
|---|---|
| tailnet の利用者 | 共有 Gateway の 80 / 443 |
| tailnet の利用者 | Split DNS の 53 |
| `tag:ci-harbor`（アプリの CI の一時端末） | 共有 Gateway の 443 |
| `tag:oci-k8s`（OCI の A1 の k3s ノード） | 共有 Gateway の 443、Split DNS の 53 |
| tailnet の管理者 | `tag:oci-k8s` の 22 / 6443 |
| `tag:k8s-egress`（自宅のクラスタの egress proxy） | `tag:oci-k8s` の 6443（自宅の ArgoCD → OCI の k3s） |
| `tag:k8s-egress` | `tag:oci-svc`（OCI の Service の proxy）の 8428 / 3100 / 3000（OCI の VictoriaMetrics・Loki・Grafana） |
| tailnet の利用者 | `tag:oci-svc` の 80 / 443（OCI の Gateway）、53（OCI の DNS） |
| `tag:oci-k8s`（OCI のアプリ） | `tag:home-svc`（自宅の PostgreSQL・api-hub の proxy）の 5432 / 3000 |

経路を増減するときは `tests` も直します。許可を誤ると、CI から Harbor、端末から Gateway への経路を塞ぎます。
workflow は `policy_file` スコープだけの OAuth クライアントを使います（repository secret の `TS_POLICY_CLIENT_ID` / `TS_POLICY_CLIENT_SECRET`）。

## Internet への公開

OCI の k3s の Gateway `public`（[oci/access/public](../manifests/oci/access/public/gateway.yaml)）が、`blog.qroksera.com` と、GitHub の webhook の `argocd-webhook.qroksera.com`（`POST /api/webhook` だけ。[GitOps](gitops.md#webhook)）を受けます。

- Cloudflare のプロキシを通します。Cloudflare のレコードは external-dns（Application `oci-external-dns`）が HTTPRoute から作ります（upsert-only なので、ほかのレコードは消しません）
- data plane の Service は `externalIPs` に oci-k8s-1 の private IP を付け、Cilium がノードの 443 で受けます。宛先は oci-k8s-1 の公開 IP です
- OCI の security list（`always-free-public-security`）と host firewall は、443 を Cloudflare の IP の範囲からだけ受けます。80 と SSH の 22 は開けていません（SSH は tailnet から入る）。security list は Git の外です
- 証明書は OCI の cert-manager の `blog-public`（Let's Encrypt）。Cloudflare の SSL の設定は **Full (strict)** で、Cloudflare から origin までも検証付きの TLS です

### Cloudflare 以外からの接続を断る（Authenticated Origin Pulls）

Cloudflare は origin に接続するとき、ホスト名ごとに登録したクライアント証明書を出します（Authenticated Origin Pulls の per-hostname）。
Gateway `public` は `tls.frontend` でその証明書を必須にし（`AllowValidOnly`）、持たない接続を TLS の段階で断ります。
IP の範囲だけで絞る場合と違い、ほかの Cloudflare の利用者が自分のゾーンからこの origin に向けても通りません。

| もの | 場所 |
|---|---|
| CA の証明書（自作、2036-12 まで。秘密鍵は残していない） | ConfigMap `nginx-gateway/cloudflare-origin-pull-ca`（[gateway.yaml](../manifests/oci/access/public/gateway.yaml)） |
| クライアント証明書と秘密鍵 | Cloudflare だけ（`blog.qroksera.com` などのホスト名に関連付け） |
| Cloudflare の設定 | SSL/TLS が Full (strict)。Authenticated Origin Pulls の per-hostname が有効 |

公開する名前を足したら、Cloudflare の per-hostname の設定にもその名前を足します（同じ証明書を使える）。足さないと、その名前は origin で断られます。
証明書を替えるときは、新しい CA とクライアント証明書を作り、Cloudflare に新しい証明書を登録して名前に関連付けたあと、ConfigMap を新しい CA に替えます
（入れ替えの間は、ConfigMap に新旧の CA を並べておけば切れません）。手順の API は Cloudflare の
[Per-hostname authenticated origin pull](https://developers.cloudflare.com/ssl/origin-configuration/authenticated-origin-pull/set-up/per-hostname/) です。

## URL を足す

1. Service の port と、呼び出し元を決める。クラスタ内からしか呼ばないなら、Route は要りません（Service の DNS 名を使う）。
2. `manifests/apps/<app>/access.yaml` に HTTPRoute を 2 つ書く（既存のアプリを写す）。
   - リダイレクト用: `sectionName: http`
   - 本体: `sectionName: https-internal`、hostname は `<名前>.internal.qroksera.com`、backend は **Service の port**
3. CoreDNS と Split DNS の `hosts` に名前を足す。
4. `sandbox` は default-deny なので、Gateway から Pod への NetworkPolicy を足す。こちらは **Pod の待受 port** を書く（[NetworkPolicy](network-policy.md#許可を足す)）。
5. 必要なら Alloy の外形監視に足す（[監視](observability.md#外形監視)）。

listener と証明書は wildcard なので追加は要りません。`sandbox` など上記 5 つ以外の namespace に Route を置く場合だけ、
Gateway の `allowedRoutes` に namespace を足します。

反映後の確認:

```bash
kubectl -n nginx-gateway get gateway,svc,certificate
kubectl -n <namespace> describe httproute <route>     # Accepted / ResolvedRefs
kubectl -n <namespace> get svc,endpointslices
curl --fail https://<名前>.internal.qroksera.com/
```

`NodePort`・`LoadBalancer`・Ingress で公開する変更は、CI とクラスタの admission の規則が止めます（[admission の規則](validation.md#admission-の規則)）。
