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
- **外向きはドメインで絞る**（2026-12-04、ユーザーが「セキュリティがより強固なほう」を選んだ）。両クラスタで Cilium の L7 proxy を有効にし（`l7Proxy: true`、増えるメモリは有効にしたときに測る）、DNS proxy を動かす
  - 宛先が決まっているもの: CiliumNetworkPolicy の `toFQDNs` でドメインごとに許可する（下の表）
  - 宛先が利用者の登録で増えるもの（rsshub、hitomi-monitor、cooklog、hitomi-pdf-monitor）: 一覧を作りきれないので「外部の 80 / 443」のまま。ただし DNS の問い合わせを全部記録し、どこへ出ているかを Hubble で追えるようにする
  - DNS の問い合わせ（kube-dns への 53）は、CiliumNetworkPolicy の DNS のルール（`rules.dns`）で許可し、DNS proxy を通す
- ドメインで絞らない許可は標準の NetworkPolicy（自宅と同じ。テストも同じ仕組みで書ける）、ドメインで絞る許可は CiliumNetworkPolicy
- OCI のノードには Cilium の host firewall も入れる（Internet に面しているので、security list に加えてノード自身でも 80 / 443・tailnet・同じサブネット以外を拒否する）
- OCI の基盤の namespace のうち、Cloudflare の token を持つ external-dns と cert-manager、Slack に送る observability も、外向きをドメインで絞る
- いきなり止めない: OCI は Cilium の監査モード（拒否せず、拒否するはずだった通信を記録する）で **24 時間**動かし（2026-12-04、ユーザーが決めた）、記録を見て許可を直してから止める。ドメインの許可の一覧も、この間の DNS の記録から作る
  - 許可を入れ終えた時点から 24 時間（曜日は選ばない）。その間に動かなかったもの（土日の market-collector など）は、自宅で付けていた許可と既知の宛先で決める
  - 24 時間では起きない通信は、記録ではなく既知の宛先で許可する: 証明書の更新（cert-manager、60 日ごと）、critical のときだけの Slack への通知（Alertmanager）、k3s の更新（週 1 回、system-upgrade-controller の drain）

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
| market-collector | 取得元のドメイン（`toFQDNs`。監査の記録から決める） | 443 |
| VictoriaMetrics（observability） | hitomi-outbox の metrics | 9090 |

hitomi-outbox が Slack に直接送るか（api-hub 経由だけか）は、監査モードの記録で確かめる。

### ドメインで絞る外向き（両クラスタ）

ドメインは監査の DNS の記録で確かめてから決める。下は今わかっている見込み。

| 送信元 | 許可するドメイン（見込み） |
|---|---|
| market-collector（OCI） | 株価・構成銘柄の取得元 |
| api-hub（自宅） | `slack.com`、`*.slack.com` |
| oci-always-free（自宅） | `*.oraclecloud.com`、`hooks.slack.com` |
| cert-manager（両方） | `acme-v02.api.letsencrypt.org`、`api.cloudflare.com`、DNS-01 の確認（`cloudflare-dns.com`） |
| external-dns（OCI） | `api.cloudflare.com` |
| Alertmanager（OCI） | `hooks.slack.com`、`hc-ping.com` |

## OCI のノードの host firewall

Cilium の host firewall（`hostFirewall.enabled: true`）を OCI だけで有効にし、ノードへの受信を CiliumClusterwideNetworkPolicy で絞る。
許可するのは、Cloudflare の範囲からの 80 / 443、tailnet（`tailscale0`）、同じサブネット（ノード同士の API・kubelet・VXLAN・health）、クラスタの中（Pod）。
間違えると API サーバーや tailnet の SSH も止まるので、host のポリシーも監査モードで始める（`policy-audit-mode` はホストにも効く）。

## 自宅の掃除

| NetworkPolicy | 直し方 |
|---|---|
| `allow-gateway-blog`、`allow-gateway-rsshub`、`allow-rsshub-cache-egress`、`allow-rsshub-cache-ingress`、`allow-market-collector-https`、`allow-hitomi-outbox-metrics` | 消す |
| `allow-hitomi-rsshub-gateway` | `hitomi-monitor` を外す（`hitomi-pdf-monitor` は自宅に残る） |
| `allow-api-hub-clients-egress` / `-ingress` | `hitomi-monitor`、`hitomi-outbox`、`market-collector` を外す（OCI からは `allow-api-hub-from-tailnet` で受ける） |
| `allow-public-web` | `hitomi-monitor`、`rsshub` を外す |

`automation/tests/setup/test_workload_networkpolicies.py` の、消した許可を前提にしたテストも直す。

## 進み具合

- 手順 1: 済み（#327）。L7 proxy を有効にした後の Cilium の agent のメモリは、自宅 353Mi / 277Mi（前は 196 / 156。組み込みの Envoy が約 49MB）、OCI 208Mi / 205Mi（前は 198 / 155）
- 手順 2: 自宅の掃除と文書の訂正。済み（#328、toFQDNs の文書の訂正は #327）
- 手順 3: 済み。OCI を監査モードにし host firewall を有効にし（#330）、許可を入れた（#331、Application `oci-core`）
  - DNS proxy を通すと OCI の Pod が名前を引けなくなった（約 15 分、許可を手で外して止血）。原因は tailscaled がノードに設定する `net.ipv4.conf.all.src_valid_mark=1` で、proxy に回したパケットをカーネルが送信元の確認で捨てていた。`k3s-bootstrap.sh` で tailscaled の設定を止めて直した（この PR）
  - **監査の 24 時間は 2026-12-04 08:26 UTC（17:26 JST）から**（許可を入れ直した時点）
- 手順 4: 済み（2026-12-05 04:30 UTC に約 20 時間ぶんを確認。夜のバッチ（market-collector の sp500・nikkei225、hitomi-monitor）は全部動いた後）
  - 監査（拒否するはずだった通信）は 94 件で、受信（host firewall を含む）は 0。足す許可は無い
    - hitomi-monitor・rsshub のブラウザーの 80 / 443 以外（`stun.cloudflare.com`、`mtalk.google.com`、広告の `adsco.re` の 2087 など）。自宅でも同じ許可で拒否していたもので、Job は成功しているので拒否のままにする
    - cooklog-backup の、許可を入れる前の試験の分
  - 基盤の外向き（external-dns、cert-manager、Alertmanager）は許可の範囲だけ。hitomi-outbox は Slack に直接は出ていない（api-hub 経由だけ）
  - market-collector を `toFQDNs` の 3 ドメインに絞った（#335）
- 手順 5: 済み（2026-12-05、ユーザーの判断で 24 時間を待たずに監査モードを外した。この PR）

## 進め方

1. **拒否と DNS を見えるようにする**（両クラスタ）: L7 proxy を有効にし（メモリを測る）、Hubble のメトリクス（`drop`、`policy` の判定、`dns`）を VictoriaMetrics に集め、拒否が続いたら warning を出す。監査モードの記録もこれで見る
2. **自宅の掃除と文書の訂正**（上の表。Pod が無いので止まるものは無い）。`network-policy.md` と Cilium の values のコメントの `toFQDNs` の記述も直す
3. **OCI に許可と host firewall を入れ、監査モードで動かす**: Cilium の `policyAuditMode: true`（OCI だけ。この間は OCI の Loki の受信の制限も記録だけになる）。DNS の記録からドメインの一覧を作る
4. **24 時間記録を見る**: hitomi-monitor と market-collector の実行を含めて、監査モードで「拒否するはずだった」通信が無いことを確かめ、あれば許可を足す
5. **止める**: `policyAuditMode` を外す。拒否のアラートと Hubble で見続ける
5'. **自宅の外向きをドメインで絞る**: api-hub・oci-always-free・cert-manager の `toFQDNs` を、自宅でも同じく監査の記録を見てから入れる（自宅の監査モードは sandbox 以外にも効くので、許可を入れる前に 24 時間記録する）
6. docs/ に移す（network-policy.md を両クラスタの構成に書き直し、oci.md の「知っておくこと」から NetworkPolicy の項を消す）

## 戻し方

- OCI の許可で何かが止まったら、`oci-core` の該当の NetworkPolicy を revert する。急ぐときは `policyAuditMode: true` に戻すと、全部の拒否が記録だけになる
- 自宅の掃除は Pod の無い許可を消すだけなので、戻すときは revert

## 決めたこと

- ドメインで絞る（L7 proxy を有効にする）: 絞る。宛先が利用者の登録で増えるものは 80 / 443 のまま、DNS を記録する（2026-12-04）
- 監査モードの期間: 許可を入れ終えてから 24 時間（その間に起きない通信は既知の宛先で許可する）
- OCI のノードの host firewall と、OCI の基盤の namespace の外向きの制限も入れる
