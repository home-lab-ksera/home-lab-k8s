# NetworkPolicy

自宅と OCI の 2 つのクラスタは、どちらも CNI の Cilium（[自宅](../manifests/infrastructure/networking/cilium/values.yaml)、[OCI](../manifests/oci/infrastructure/cilium/values.yaml)）が eBPF で通信を制限します。
考え方は 2 つのクラスタで同じです。

- **アプリの namespace は default-deny（受信・送信とも）で、通信の相手ごとに許可します。**
  default-deny と DNS の許可は namespace ごとに書かず、自宅と OCI で共有する CiliumClusterwideNetworkPolicy
  （[core/shared/clusterwide-networkpolicies.yaml](../manifests/core/shared/clusterwide-networkpolicies.yaml)）でまとめてかけます。
  相手の指定は、クラスタの中はラベル、外は IP（`ipBlock`）です。
  もう一方のクラスタの Service は、tailnet の proxy の IP（`/32`）で指定します。
- **基盤の namespace は、受信を絞る必要があるものと、外部の秘密（Cloudflare の token、Slack の webhook）を持つものの外向きだけを絞ります。**
- **外向きは、宛先が決まっているものはドメインで絞ります**（CiliumNetworkPolicy の `toFQDNs`）。
  宛先が利用者の登録で増えるもの（rsshub、hitomi-monitor、hitomi-pdf-monitor）は「外部の 80 / 443」のままにし、DNS の問い合わせを Hubble に記録します。
  cooklog（レシピサイト 3 つと Slack）と portfolio（Yahoo Finance と投信 2 社）は取得先が固定なので、`toFQDNs` でドメインを絞ります。
- ドメインで絞らない許可は標準の NetworkPolicy、ドメインで絞る許可は CiliumNetworkPolicy で書きます。
- **ノードへの受信も絞ります。** 自宅は Talos の ingress firewall（`NetworkDefaultActionConfig` / `NetworkRuleConfig`、[ホストとノード](nodes.md#ノードの-ingress-ファイアウォール)）、OCI は Internet に面しているので Cilium の host firewall と security list で絞ります。

## どこを絞っているか

| Namespace | 自宅 | OCI |
|---|---|---|
| `sandbox` | 受信・送信とも default-deny | 受信・送信とも default-deny |
| `harbor` | 受信・送信とも default-deny | 無い |
| `database`、`rustfs` | 受信だけ（PostgreSQL・PgBouncer、RustFS への接続元を限定） | 無い |
| `trivy-system` | 受信・送信とも default-deny（Harbor と `mirror.gcr.io` への外向きだけ。下の「定義の場所」） | 受信・送信とも default-deny（自宅の Harbor と `mirror.gcr.io`・Docker Hub への外向きだけ） |
| `observability` | 制限なし | Loki への受信、Alertmanager の外向き（`hooks.slack.com`、`hc-ping.com`） |
| `node-logs` | 制限なし | 制限なし |
| `cert-manager` | controller の外向き（Let's Encrypt、`api.cloudflare.com`、DoH の `1.1.1.1`） | 同じ |
| `external-dns` | 無い | 外向き（`api.cloudflare.com`） |
| `arc-runners`、`buildkit` | 無い | 受信・送信とも default-deny（下の「OCI の CI」） |
| `argocd` | upstream のポリシー + argocd-server の受信を Gateway と Tailscale の proxy に限定（[argocd-config](../manifests/platform/argocd-config/argocd-server-network-policy.yaml)） | 無い |
| それ以外（`external-secrets-system`、`nginx-gateway`、`tailscale` など） | 制限なし | 制限なし |
| ノード | Talos の ingress firewall（[ホストとノード](nodes.md#ノードの-ingress-ファイアウォール)） | host firewall（下の「OCI のノード」） |

## 定義の場所

| ファイル | 内容 |
|---|---|
| [core/workload-networkpolicies.yaml](../manifests/core/workload-networkpolicies.yaml) | `sandbox`・`harbor` のアプリ・Harbor の許可（default-deny と DNS は shared） |
| [core/shared/clusterwide-networkpolicies.yaml](../manifests/core/shared/clusterwide-networkpolicies.yaml) | 自宅と OCI の `sandbox`・`harbor`・`sandbox-browser` の default-deny と DNS の許可（CiliumClusterwideNetworkPolicy。両クラスタの core / oci-core が参照） |
| [core/application-networkpolicies.yaml](../manifests/core/application-networkpolicies.yaml) | Gateway → media API、VictoriaMetrics・vmagent → アプリの metrics |
| [core/networkpolicies.yaml](../manifests/core/networkpolicies.yaml) | RustFS への受信（Gateway、api-hub） |
| [shared-postgresql/postgresql.yaml](../manifests/platform/shared-postgresql/postgresql.yaml)、[postgresql-pooler-networkpolicy.yaml](../manifests/platform/shared-postgresql/postgresql-pooler-networkpolicy.yaml)、[application-networkpolicy.yaml](../manifests/platform/shared-postgresql/application-networkpolicy.yaml) | PostgreSQL と PgBouncer（Pooler）への受信と、sandbox からの送信 |
| [rustfs/lifecycle-networkpolicy.yaml](../manifests/platform/rustfs/lifecycle-networkpolicy.yaml) | lifecycle Job → RustFS |
| [oci/observability/loki-networkpolicy.yaml](../manifests/oci/observability/loki-networkpolicy.yaml) | OCI の Grafana・`node-logs` の `alloy-node` と Tailscale の proxy（自宅の Alloy から）→ Loki |
| [apps/nature-remo/access.yaml](../manifests/apps/nature-remo/access.yaml) | nature-remo の受信と、Remo 本体への送信 |
| [core/fqdn-egress.yaml](../manifests/core/fqdn-egress.yaml) | 自宅の sandbox のドメインで絞る外向き（api-hub、cooklog、portfolio） |
| [core/trivy-egress.yaml](../manifests/core/trivy-egress.yaml) | 自宅の Trivy Operator の外向き（Harbor、`mirror.gcr.io`）と vmagent からの metrics 受信 |
| [oci/core/trivy-egress.yaml](../manifests/oci/core/trivy-egress.yaml) | OCI の Trivy Operator の外向き（自宅の Harbor、`mirror.gcr.io`、Docker Hub の `*.docker.io`・`hub.docker.com`・`production.cloudfront.docker.com` など、`check.trivy.dev`）と VictoriaMetrics からの metrics 受信 |
| [security/cert-manager/egress.yaml](../manifests/infrastructure/security/cert-manager/egress.yaml) | 自宅の cert-manager の外向き |
| [oci/core/sandbox-networkpolicies.yaml](../manifests/oci/core/sandbox-networkpolicies.yaml) | OCI の sandbox の許可（Application `oci-core`） |
| [oci/core/sandbox-browser-networkpolicies.yaml](../manifests/oci/core/sandbox-browser-networkpolicies.yaml) | OCI の sandbox-browser の許可（Application `oci-core`） |
| [oci/core/infrastructure-egress.yaml](../manifests/oci/core/infrastructure-egress.yaml) | OCI の external-dns・cert-manager・Alertmanager の外向き |
| [oci/core/host-firewall.yaml](../manifests/oci/core/host-firewall.yaml) | OCI のノードへの受信（host firewall） |
| [talos/patches/common.yaml](../automation/infrastructure/talos/patches/common.yaml) | 自宅のノードへの受信（Talos の ingress firewall） |
| [oci/platform/buildkit/networkpolicies.yaml](../manifests/oci/platform/buildkit/networkpolicies.yaml) | OCI の runner と buildkitd |

## 自宅の sandbox で許可している通信

| 送信元 | 宛先 |
|---|---|
| すべての Pod | CoreDNS（53） |
| 共有 Gateway | cooklog:3000、dashboard:80、media-api:3000、api-hub:3000、nature-remo:8080、portfolio:3000 |
| home-camera-recorder、home-camera-summary、hitomi-pdf-monitor、media-api、cooklog | api-hub:3000 |
| api-hub | RustFS:9000 |
| `database.k8s-myhome.local/shared-postgresql: "true"` のラベルを持つ Pod | PostgreSQL:5432 |
| hitomi-pdf-monitor | 共有 Gateway:443（内部の RSSHub URL を使うため。RSSHub は OCI にあり、Gateway から中継する） |
| hitomi-pdf-monitor | 外部の 80 / 443 |
| api-hub | `slack.com`、`files.slack.com` の 443 |
| cooklog | `delishkitchen.tv`、`www.kurashiru.com`、`www.sirogohan.com`、`slack.com`・`*.slack.com` の 443（`allow-cooklog-domains`） |
| portfolio | `*.finance.yahoo.com`、`www.am.mufg.jp`、`www.rakuten-toushin.co.jp` の 443（`allow-portfolio-domains`） |
| home-camera-recorder | カメラ `192.168.10.7` の RTSP（TCP 554、UDP 1024-65535。UDP は受信も許可） |
| nature-remo | Remo 本体 `192.168.10.2:80` |
| VictoriaMetrics、vmagent | api-hub:3000、media-api:3000、home-camera-recorder:9090（metrics） |
| Tailscale の proxy（OCI の k3s から tailnet で） | api-hub:3000（`allow-api-hub-from-tailnet`）、PostgreSQL:5432 |

`harbor` では、Harbor の Pod 同士、Gateway → core / portal（8080）、Harbor → PostgreSQL（5432）を許可しています。

「外部」は `0.0.0.0/0` から private・loopback・link-local・CGNAT の範囲を除いたものです。IPv6 の許可はありません。

## OCI の sandbox で許可している通信

| 送信元 | 宛先 |
|---|---|
| すべての Pod | CoreDNS（53、DNS のルール付き） |
| OCI の Gateway（`nginx-gateway-nginx`）、公開の Gateway（`public`） | rsshub:1200、blog:80（公開は blog だけ） |
| Tailscale の proxy（自宅の Gateway からの中継） | rsshub:1200、blog:80 |
| rsshub | rsshub-redis:6379 |
| `database.k8s-myhome.local/shared-postgresql: "true"` のラベルを持つ Pod | 自宅の PostgreSQL の proxy（`100.99.208.94/32`）:5432 |
| market-collector | 自宅の api-hub の proxy（`100.115.74.5/32`）:3000 |
| sandbox-browser の hitomi-monitor | 自宅の api-hub の proxy（`100.115.74.5/32`）:3000 |
| sandbox-browser の hitomi-monitor | OCI の Gateway:443（内部の RSSHub の URL） |
| rsshub、sandbox-browser の hitomi-monitor | 外部の 80 / 443 |
| market-collector | `en.wikipedia.org`、`indexes.nikkei.co.jp`、`query1.finance.yahoo.com` の 443 |
| cooklog-backup、cooklog-restore-drill | メタデータ（`169.254.169.254:80`）、`auth`・`objectstorage.ap-tokyo-1.oraclecloud.com` の 443 |
| hitomi-metrics | VictoriaMetrics:8428（metrics の push） |

`sandbox-browser` は Selenium の sidecar を使う `hitomi-monitor` だけの namespace です。受信は許可せず（default-deny）、
送信は上の表の hitomi-monitor の行だけです。自宅の PostgreSQL の proxy への接続も同じラベルで許可します。

proxy の IP は、作り直すと変わることがあります（[OCI のクラスタ](oci.md#作り直すと変わる値)）。

## OCI の CI（`arc-runners`、`buildkit`）

| 送信元 | 宛先 |
|---|---|
| runner（`oci-arm64`）、buildkitd | CoreDNS（53） |
| runner | buildkitd:1234、外部の 443（GitHub）、Harbor（`192.168.122.100:443`、公開の確認） |
| buildkitd | 外部の 80 / 443（ベースイメージと依存）、Harbor（`192.168.122.100:443`、push） |

buildkitd への受信は runner からだけです。runner への受信はありません。

## OCI のノード（host firewall）

Cilium の host firewall（`hostFirewall.enabled: true`、OCI だけ）で、ノードへの受信を次だけにしています。

- クラスタの中（Pod、`fromEntities: cluster`）
- 同じサブネット（`10.20.1.0/24`。ノード同士の API・kubelet・VXLAN・health）と tailnet（`100.64.0.0/10`）
- tailscaled の UDP 41641
- Cloudflare の IPv4 の範囲からの 443（公開の Gateway。security list と同じ範囲）

Cloudflare の範囲は、host firewall と OCI の security list に直接書いています。Cloudflare が範囲を変えたら（<https://www.cloudflare.com/ips-v4>）、両方を直します。

## 知っておくこと

- **標準の NetworkPolicy では宛先のドメインを絞れません。** 外部 443 を許可した Pod は、どの HTTPS サイトにも接続できます。
  ドメインで絞るには CiliumNetworkPolicy の `toFQDNs` を使います。Cilium の DNS proxy（L7 proxy を有効にしたときだけ動く）が DNS の答えから IP を覚えるので、
  同じ Pod の DNS の問い合わせを、DNS のルール（`rules.dns`）付きで許可する必要があります。取得元を足したら、`toFQDNs` にもドメインを足します。
- **`toFQDNs` の `matchPattern` の `*` は 1 段のサブドメインにだけ当たります。** `*.oraclecloud.com` は `identity.ap-tokyo-1.oraclecloud.com` に当たりません。
- **Tailscale を入れたノードでは、tailscaled の `src_valid_mark=1` で DNS proxy が答えなくなります。** OCI は `k3s-bootstrap.sh` が止めています（[OCI のクラスタ](oci.md#リポジトリの外にある設定)）。
- **ブラウザーを使うアプリ（rsshub、hitomi-monitor）は、80 / 443 以外（QUIC、STUN、広告の別 port）への拒否が少し出ます。** ブラウザーが TCP の 443 に戻るので、取得は成功します。
  閉じた後に届いた DNS の答えに Pod が返す ICMP（port unreachable、宛先は kube-dns の Service の IP）の拒否も出ますが、名前解決は成功しています。
- **Gateway を許可すると、同じ Gateway の他の URL にも届きます。** hitomi からは RSSHub 以外の内部 URL にも到達できます。
- **許可は足し算です。** 狭いポリシーを足しても、別の広い許可は消えません。
- **Service の port と Pod の port は別です。** Service が 80 → 8080 なら、HTTPRoute は 80、NetworkPolicy は 8080 を書きます。
- **Gateway 経由の通信の送信元は NGINX の Pod です。** 利用者の IP や HTTP のパスでは絞れません。
- **イメージの pull はノードの通信です。** Pod の Egress の許可とは関係ありません。
- **同じノードのホストから Pod への通信は許可されます。** kubelet の probe が該当します。
  別ノードのホスト（API サーバーなど）からの通信は `ipBlock` では選べません（Cilium はノードを CIDR で照合しない）。
  default-deny の namespace でそれを受けるには、CiliumNetworkPolicy の `fromEntities: [remote-node]` が要ります。
- **Service の IP や Gateway の VIP への送信は、転送先の Pod への通信として評価されます。** Cilium が Pod から出るパケットの宛先を、ポリシーの判定より先に Pod に書き換えるためです。
  hitomi の Gateway VIP（`192.168.122.100`）の `ipBlock` は使われず、同じポリシーの NGINX の Pod の許可が効きます。
- **agent が止まっても、動いている Pod のポリシーは効き続けます。** 止まったノードでは新しい Pod に IP が付かず、ポリシーの変更も反映されません。
  停止は `CiliumAgentUnavailable` が通知します。

## 許可を足す

1. 送信元と宛先の namespace・Pod のラベル、Pod の待受 port を決める。
2. `sandbox` は送信も default-deny なので、Pod 同士の通信は **送信側の Egress と受信側の Ingress の両方** を書く。
3. 同じ `from` / `to` の要素に `namespaceSelector` と `podSelector` を並べると「両方を満たす」、別の要素に書くと「どちらかを満たす」になる。
4. DB を使う Pod には `database.k8s-myhome.local/shared-postgresql: "true"` のラベルを付ける（ポリシーの追加は不要）。
5. metrics を収集させるなら、[application-networkpolicies.yaml](../manifests/core/application-networkpolicies.yaml) に VictoriaMetrics と vmagent からの受信を足す。

`automation/tests/setup/test_workload_networkpolicies.py` が許可の組み合わせを検証しています。許可を変えたらテストも直します。

## 確認

```bash
kubectl -n kube-system exec ds/cilium -- cilium-dbg status
kubectl get networkpolicy -A
# 拒否された通信（ds/cilium は 1 台の agent に入るので、見たいノードの Pod を指定する）
kubectl -n kube-system exec <cilium-xxxxx> -- hubble observe --verdict DROPPED --last 50
# Pod の DNS の問い合わせ（toFQDNs に足すドメインを探す）
kubectl -n kube-system exec <cilium-xxxxx> -- hubble observe --type l7 --protocol dns --pod sandbox/<pod>
```

Hubble の記録は agent の中に十数分ぶんしか残りません。長い期間は VictoriaMetrics のメトリクスで見ます（`site` は `home` / `oci`）。
拒否が 15 分続くと `NetworkPolicyDrops`（warning）が通知されます。

| 見たいもの | メトリクス |
|---|---|
| 拒否（ポリシーによるもの） | `hubble_drop_total{reason="POLICY_DENIED"}`（`source`、`destination`） |
| ポリシーの判定（許可・拒否・監査） | `hubble_policy_verdicts_total`（`action`、`source`、`destination` にドメイン） |
| DNS の問い合わせ | `hubble_dns_queries_total`（DNS のルールのある Pod だけ。`source`、`query`） |

拒否の確認は、Pod から Pod へ実際に接続して行います。port-forward やノードからの接続では確認になりません。
HTTP 403 が返るのは、通信がアプリまで届いている状態です。
検証用の Pod に本番の Service と同じラベルを付けると、Service の配信先に入ってしまうので避けます。

切り戻しは Git の revert です。新しい許可を試すときや、急いで全部の拒否を止めたいときは、Cilium の values で `policyAuditMode: true` にすると、
拒否せずに「拒否するはずだった」通信を記録します（`hubble_policy_verdicts_total{action="audit"}`）。クラスタ全体の制限が止まるので、長く置きません。
ポリシーの誤りで ArgoCD 自体が同期できなくなった場合は、
該当の NetworkPolicy を `kubectl delete` で外してから Git を直します（selfHeal で戻るため、先に Git を直せるならそうします）。
