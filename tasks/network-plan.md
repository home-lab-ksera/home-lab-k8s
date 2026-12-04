# ネットワークの全体計画（自宅と OCI）

OCI のクラスタができて（[OCI のクラスタ](../docs/oci.md)）、アプリが自宅と OCI に分かれた。
通信の制限を、2 つのクラスタと tailnet と Internet の入口を通して見直す。終わったら docs/ に移し、このファイルを消す。

## 今の状態

| 層 | 自宅 | OCI |
|---|---|---|
| Internet の入口 | 無い | Gateway `public`（`blog.qroksera.com` だけ）。security list で Cloudflare の範囲の 80 / 443 だけ |
| ノード | ホストの ufw（[ホストとノード](../docs/nodes.md)） | security list（同じサブネットと Cloudflare だけ）、iptables（同じサブネットと Pod だけ）。公開 IP の 22 は閉じている |
| tailnet | ACL（[policy.hujson](../tailscale/policy.hujson)）。タグごとに宛先と port を絞っている | 同じ ACL |
| アプリの namespace（sandbox） | default-deny。通信の相手ごとに許可（37 個の NetworkPolicy） | **何も無い（全部通る）** |
| 基盤の namespace | 受信だけ絞るもの（database、rustfs、observability の Loki）以外は絞らない | Loki への受信だけ |
| 拒否の記録 | Hubble（各ノードの agent の中、十数分ぶん）。メトリクスもアラートも無い | 同じ |

## 問題

1. **OCI の sandbox に NetworkPolicy が無い。** rsshub・market-collector・hitomi・blog は、自宅では相手を絞っていたのに、OCI ではどこへでも出られ、どこからでも受ける
2. **自宅に、移したアプリ向けの許可が 11 個残っている**（下の表）。Pod は無いので今は害が無いが、同じ名前のラベルの Pod を自宅に作ると、意図しない許可が付く。文書（network-policy.md の表）とも食い違う
3. **ドメインで絞れるという文書の記述が誤り。** `toFQDNs` に要る Cilium の DNS proxy は、L7 proxy を切っている（`l7Proxy: false`、メモリのため）と起動しない（`pkg/fqdn/bootstrap/dns_proxy.go`）。自宅も OCI も、今はドメインでは絞れない
4. **拒否に気づけない。** 許可が足りずに落ちた通信は、Hubble の短い記録にしか残らない。OCI に許可を入れると、1 日数回のバッチ（hitomi-monitor、market-collector）の取りこぼしを見逃しやすい

## 方針

- 2 つのクラスタで同じ考え方にする: **アプリの namespace は default-deny（受信・送信とも）で、通信の相手ごとに許可する。基盤の namespace は今と同じく、受信を絞る必要があるものだけ**
- 相手の指定は、クラスタの中はラベル、外は IP（`ipBlock`）。もう一方のクラスタの Service は、tailnet の proxy の IP（`/32`）で指定する。Cilium は Service の宛先を Pod（または外の IP）に書き換えてからポリシーを判定するので、宛先の Service の IP ではなく転送先で書く
- 書き方は標準の NetworkPolicy のまま（自宅と同じ。テストも同じ仕組みで書ける）
- ドメインでは絞らない（問題 3）。外向きは今と同じく「外部の 80 / 443」まで。ドメインで絞りたくなったら、L7 proxy を有効にしてメモリを測ってから決める
- いきなり止めない: OCI は Cilium の監査モード（拒否せず、拒否するはずだった通信を記録する）で 1 週間動かし、記録を見て許可を直してから止める

## OCI の sandbox で許可するもの

自宅の [workload-networkpolicies.yaml](../manifests/core/workload-networkpolicies.yaml) の同じアプリの許可を基にする。置き場所は `manifests/oci/core/`（新しい Application `oci-core`）。

| 送信元 | 宛先 | port |
|---|---|---|
| すべての Pod | CoreDNS（kube-system） | 53 |
| OCI の Gateway（`nginx-gateway` の NGF の Pod） | rsshub、blog | 1200、80 |
| Tailscale の proxy（自宅の Gateway からの中継。`tailscale.com/parent-resource=rsshub` / `blog`） | rsshub、blog | 1200、80 |
| rsshub | rsshub-redis | 6379 |
| hitomi-monitor、hitomi-outbox、hitomi-migration、market-collector | 自宅の PostgreSQL の proxy（`ipBlock` `100.101.144.118/32`） | 5432 |
| hitomi-monitor、hitomi-outbox、market-collector | 自宅の api-hub の proxy（`ipBlock` `100.80.107.77/32`） | 3000 |
| hitomi-monitor | OCI の Gateway（内部の RSSHub の URL） | 443 |
| rsshub、hitomi-monitor | 外部（private・CGNAT などを除く） | 80、443 |
| market-collector | 外部 | 443 |
| VictoriaMetrics（observability） | hitomi-outbox の metrics | 9090 |

hitomi-outbox が Slack に直接送るか（api-hub 経由だけか）は、監査モードの記録で確かめる。

## 自宅の掃除

| NetworkPolicy | 直し方 |
|---|---|
| `allow-gateway-blog`、`allow-gateway-rsshub`、`allow-rsshub-cache-egress`、`allow-rsshub-cache-ingress`、`allow-market-collector-https`、`allow-hitomi-outbox-metrics` | 消す |
| `allow-hitomi-rsshub-gateway` | `hitomi-monitor` を外す（`hitomi-pdf-monitor` は自宅に残る） |
| `allow-api-hub-clients-egress` / `-ingress` | `hitomi-monitor`、`hitomi-outbox`、`market-collector` を外す（OCI からは `allow-api-hub-from-tailnet` で受ける） |
| `allow-public-web` | `hitomi-monitor`、`rsshub` を外す |

`automation/tests/setup/test_workload_networkpolicies.py` の、消した許可を前提にしたテストも直す。

## 進め方

1. **拒否を見えるようにする**（両クラスタ）: Hubble のメトリクス（`drop`、`policy` の判定）を有効にして VictoriaMetrics に集め、sandbox で拒否が続いたら warning を出す。監査モードの記録もこれで見る
2. **自宅の掃除と文書の訂正**（上の表。Pod が無いので止まるものは無い）。`network-policy.md` と Cilium の values のコメントの `toFQDNs` の記述も直す
3. **OCI に許可を入れ、監査モードで動かす**: Cilium の `policyAuditMode: true`（OCI だけ。この間は OCI の Loki の受信の制限も記録だけになる）
4. **1 週間記録を見る**: hitomi-monitor（1 日 6 回）、market-collector（平日 2 回）、k3s の更新の drain を含めて、監査モードで「拒否するはずだった」通信が無いことを確かめ、あれば許可を足す
5. **止める**: `policyAuditMode` を外す。拒否のアラートと Hubble で 1 週間見る
6. docs/ に移す（network-policy.md を両クラスタの構成に書き直し、oci.md の「知っておくこと」から NetworkPolicy の項を消す）

## 戻し方

- OCI の許可で何かが止まったら、`oci-core` の該当の NetworkPolicy を revert する。急ぐときは `policyAuditMode: true` に戻すと、全部の拒否が記録だけになる
- 自宅の掃除は Pod の無い許可を消すだけなので、戻すときは revert

## 決めること

- ドメインで絞る（L7 proxy を有効にする）か: この計画では絞らない
- 監査モードの期間: 1 週間
