# NetworkPolicy

NetworkPolicy は CNI の [Cilium](../manifests/infrastructure/networking/cilium/values.yaml) が eBPF で実行します。
ここにあるのは標準の NetworkPolicy だけで、Cilium 独自の CiliumNetworkPolicy はまだ使っていません。

## どこを絞っているか

| Namespace | 方針 |
|---|---|
| `sandbox`、`tools`、`harbor` | 受信・送信とも default-deny。必要な通信だけを許可 |
| `database`、`rustfs` | 受信だけを絞る（PostgreSQL、RustFS への接続元を限定） |
| `observability` | 自宅は制限なし。OCI では Loki への受信だけを絞る（[loki-networkpolicy.yaml](../manifests/oci/observability/loki-networkpolicy.yaml)） |
| `argocd` | upstream が同梱するポリシー |
| それ以外（`cert-manager`、`external-secrets-system`、`nginx-gateway`、`tailscale` など） | 制限なし |

基盤の namespace を絞っていないのは、入口が LAN と Tailscale に限られていて、保守の手間に見合わないためです。

## 定義の場所

| ファイル | 内容 |
|---|---|
| [core/workload-networkpolicies.yaml](../manifests/core/workload-networkpolicies.yaml) | `sandbox`・`tools`・`harbor` の default-deny と、アプリ・Harbor の許可 |
| [core/application-networkpolicies.yaml](../manifests/core/application-networkpolicies.yaml) | Gateway → media API、VictoriaMetrics・vmagent → アプリの metrics |
| [core/networkpolicies.yaml](../manifests/core/networkpolicies.yaml) | RustFS への受信（Gateway、api-hub） |
| [shared-postgresql/postgresql.yaml](../manifests/platform/shared-postgresql/postgresql.yaml)、[application-networkpolicy.yaml](../manifests/platform/shared-postgresql/application-networkpolicy.yaml) | PostgreSQL への受信と、sandbox からの送信 |
| [rustfs/lifecycle-networkpolicy.yaml](../manifests/platform/rustfs/lifecycle-networkpolicy.yaml) | lifecycle Job → RustFS |
| [oci/observability/loki-networkpolicy.yaml](../manifests/oci/observability/loki-networkpolicy.yaml) | OCI の Grafana と Tailscale の proxy（自宅の Alloy から）→ Loki |
| [apps/nature-remo/access.yaml](../manifests/apps/nature-remo/access.yaml) | nature-remo の受信と、Remo 本体への送信 |

## sandbox で許可している通信

自宅の sandbox です。OCI に移したアプリ（rsshub、market-collector、hitomi、blog）の許可は OCI の k3s の [oci/core](../manifests/oci/core/) にあります（[ネットワークの計画](../tasks/network-plan.md) の監査モードの途中）。

| 送信元 | 宛先 |
|---|---|
| すべての Pod | CoreDNS（53） |
| 共有 Gateway | cooklog:3000、dashboard:80、media-api:3000、api-hub:3000、nature-remo:8080 |
| home-camera-recorder、home-camera-summary、hitomi-pdf-monitor、media-api、cooklog | api-hub:3000 |
| api-hub | RustFS:9000 |
| `database.k8s-myhome.local/shared-postgresql: "true"` のラベルを持つ Pod | PostgreSQL:5432 |
| hitomi-pdf-monitor | 共有 Gateway:443（内部の RSSHub URL を使うため。RSSHub は OCI にあり、Gateway から中継する） |
| api-hub、hitomi-pdf-monitor | 外部の 80 / 443 |
| cooklog、oci-always-free | 外部の 443 |
| home-camera-recorder | カメラ `192.168.10.4` の RTSP（TCP 554、UDP 1024-65535。UDP は受信も許可） |
| nature-remo | Remo 本体 `192.168.10.2:80` |
| VictoriaMetrics、vmagent | api-hub:3000、media-api:3000、home-camera-recorder:9090（metrics） |
| Tailscale の proxy（OCI の k3s から tailnet で） | api-hub:3000（`allow-api-hub-from-tailnet`）、PostgreSQL:5432 |

`harbor` では、Harbor の Pod 同士、Gateway → core / portal（8080）、Harbor → PostgreSQL（5432）を許可しています。

「外部」は `0.0.0.0/0` から private・loopback・link-local・CGNAT の範囲を除いたものです。IPv6 の許可はありません。

## 知っておくこと

- **標準の NetworkPolicy では宛先のドメインを絞れません。** 外部 443 を許可した Pod は、どの HTTPS サイトにも接続できます。
  ドメインで絞るには CiliumNetworkPolicy の `toFQDNs` を使います。Cilium の DNS proxy（L7 proxy を有効にしたときだけ動く）が DNS の答えから IP を覚えるので、
  同じ Pod の DNS の問い合わせを、DNS のルール（`rules.dns`）付きで許可する必要があります。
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
```

拒否の確認は、Pod から Pod へ実際に接続して行います。port-forward やノードからの接続では確認になりません。
HTTP 403 が返るのは、通信がアプリまで届いている状態です。
検証用の Pod に本番の Service と同じラベルを付けると、Service の配信先に入ってしまうので避けます。

切り戻しは Git の revert です。ポリシーの誤りで ArgoCD 自体が同期できなくなった場合は、
該当の NetworkPolicy を `kubectl delete` で外してから Git を直します（selfHeal で戻るため、先に Git を直せるならそうします）。
