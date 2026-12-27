# アプリ一覧

アプリはすべて `sandbox` namespace にあり、1 アプリが 1 つの ArgoCD Application です。
Selenium の sidecar を使う `hitomi-monitor` だけは、OCI の `sandbox-browser` namespace にあります。
rsshub、market-collector、hitomi、blog は OCI の k3s で動きます（Application の destination が `oci`）。
OCI のアプリは、自宅の PostgreSQL と api-hub を自宅と同じ名前で使います（[oci/platform/home-services](../manifests/oci/platform/home-services/)）。
ソースは `home-lab-ksera` の各リポジトリ、マニフェストは [manifests/apps/](../manifests/apps/) にあります。
追加と配布の手順は [アプリ配布](app-delivery.md) です。

| Application | リポジトリ | 役割 | URL |
|---|---|---|---|
| api-hub | api-hub | S3 と Slack への窓口。通知キューを持つ。dashboard から failed / uncertain の確認と再試行ができる | `api-hub`（読み取りと通知の確認・再試行） |
| dashboard | dashboard | 個人用の Web UI（メディア・カメラ録画・失敗管理・リモコン・レシピ・通知） | `dashboard`（`/media/` は media-api） |
| hitomi | hitomi | 定期的に収集し、新着を通知に回す | なし |
| hitomi-pdf | hitomi-pdf-batch | メディア（PDF・動画）の取得とカタログ | `dashboard` の `/media/` |
| home-camera | home-camera | カメラの録画と S3 への送信、動きの解析と朝の通知 | なし |
| market-collector | market-collector | S&P500・日経225 の全構成銘柄の終値と出来高、組み入れ・除外を DB に保存し、MVP 該当銘柄を通知 | なし |
| nature-remo | nature-remo | 家電リモコンの API（Nature Remo の Local API）。画面は dashboard の「リモコン」 | `dashboard` の `/remo/api/` |
| rsshub | RSSHub-private | RSS の生成 | `rsshub` |
| blog | blog | 静的サイト | `blog` |
| cooklog | cookLog | レシピの取り込み（Slack・dashboard）と検索の API。画面は dashboard の「レシピ」 | `dashboard` の `/cook/api/` |
| portfolio | portfolio | 株式・投資信託・現金の資産を日次で記録し、画面に返す API とバッチ。画面は dashboard の「資産」 | `dashboard` の `/portfolio/api/` |

```mermaid
flowchart LR
  CAM[カメラ RTSP] --> REC[home-camera: recorder] --> SPOOL[(spool PVC)] --> UP[uploader]
  UP --> API[api-hub]
  HIT[hitomi-monitor] --> API
  RSS[rsshub] --> HIT
  RSS --> PLAN[hitomi-pdf-monitor]
  PLAN --> MDB[(media DB)] --> MW[media-worker] --> API
  API --> S3[(RustFS)]
  API --> SLACK[Slack]
  VIEW[dashboard] --> MAPI[media-api] --> MDB
  VIEW -->|署名付き URL| S3
```

S3 と Slack に直接つなぐのは api-hub だけです。ほかのアプリは `http://api-hub.sandbox.svc:3000` を呼びます。

## api-hub

API と設定は [api-hub の README](https://github.com/home-lab-ksera/api-hub#readme)、通知キューの詳細は [notification-state.md](https://github.com/home-lab-ksera/api-hub/blob/main/docs/notification-state.md) にあります。

- Rollout 1 つ（`--serve`）で、HTTP API と通知の配送を同じプロセスで動かします。replica 1。更新時は旧 Pod を止めてから新しい Pod を作るため（canary の maxSurge 0）、短い停止があります。
  呼び出し側は再試行します。
- 通知は DB（`api_hub`）のキューに永続化してから Slack へ送ります。API の 202 は「受け付けた」の意味で、送信完了ではありません。
- 終了時は新しい処理を始めず、進行中の HTTP と通知を待ってから止まります（終了猶予 90 秒）。
- Slack への送信結果が分からないもの（uncertain）は自動では再送しません。Slack を確認してから手で再試行します。
- migration は PreSync の Job（`--migrate`）で、同期のたびに先に実行されます。

## hitomi

OCI の k3s で動きます。hitomi-monitor のブラウザーは arm64 にも対応した `selenium/standalone-chromium` です。

収集と通知の規則、失敗の管理 CLI は [hitomi の docs/state.md](https://github.com/home-lab-ksera/hitomi/blob/main/docs/state.md) にあります。

| workload | 内容 |
|---|---|
| CronJob `hitomi-monitor` | JST 02:55 から 4 時間ごと。収集して新着を DB に記録し、api-hub に通知を送る |
| CronJob `hitomi-metrics` | 5 分ごと。DB の業務状態を集計し、OCI の VictoriaMetrics に送る |

- 収集には Selenium が要ります。CronJob の native sidecar（`restartPolicy: Always` の init container）として、収集のときだけ起動します。
  Grid の準備ができるまで本体は始まらず、本体が終わると sidecar も止まります。本体は `127.0.0.1:4444` に接続します。
- Selenium の sidecar は root で動くため、`hitomi-monitor` は `sandbox-browser`（enforce baseline）に置きます。
  ほかの workload は `sandbox`（enforce restricted）にあります。`sandbox-browser` の通信許可は [NetworkPolicy](network-policy.md#oci-の-sandbox-で許可している通信) にあります。
- Job は同時実行なし、再試行なし、上限 2 時間です。失敗した項目は DB の履歴をもとに次回以降に再試行されます。
- 新着の判定は DB の履歴で行います。RSS の取得に失敗しても、すでに記録済みの未処理分は処理します。
- 通知は収集の処理の中で api-hub に直接送ります（outbox はありません）。api-hub が受け付けなかったときは記録して次の収集で送り直します。
  Slack に届いたかは api-hub 側で見ます。

## hitomi-pdf（media）

実行モード、エラーごとの再試行、失敗の管理は [hitomi-pdf-batch の docs/stateful-media.md](https://github.com/home-lab-ksera/hitomi-pdf-batch/blob/main/docs/stateful-media.md) にあります。

| workload | 内容 |
|---|---|
| CronJob `hitomi-pdf-monitor` | JST 00:50 と 07:50。`--plan` で取得する項目を DB に登録 |
| Rollout `media-worker` | `--worker`。登録された項目を取得し、api-hub 経由で S3 に置く |
| Rollout `media-api` | `--serve`。カタログの API と PDF・動画のアップロード。dashboard が使う |
| CronJob `media-reconcile` | 毎時 20 分。failed の自動再試行、期限切れや古い未完了の整理（S3 には接続しない） |
| CronJob `media-verify-objects` | 毎日 04:40 JST。カタログにあるオブジェクトが S3 に実在するか確認 |

- 取得は 1 項目ずつ、lease と再試行（最大 8 回）で管理します。失敗を一括で取り直すことはしません。8 回失敗した項目は、`media-reconcile` が 1 日 1 回、3 回まで自動で再試行します。
- worker の一時領域はノードのディスク上の emptyDir（6GiB）です。1 ファイルの上限は 5GiB で、ノードの空きを 4GiB 残せないときは中断して再試行に回します。
  worker は replica 1 で、更新時は旧 Pod を止めてから新しい Pod を作ります（maxSurge 0。一時領域を共有しないため）。
- PDF と動画は、ブラウザーが署名付き URL で S3 から直接取得します。URL は api-hub が発行します。
- S3 のオブジェクトは 30 日で消えます（[RustFS](storage.md#30-日で消す)）。カタログ側の期限整理は `media-reconcile` が行います。
  dashboard の「保存」は、そのファイルを lifecycle の無い `pdfs-saved` に移し、解除するまで永久に残します。解除すると `pdfs` に戻り、解除から 30 日で消えます。
- 既存の S3 オブジェクトをカタログに登録し直す `--import` は、通常の同期では実行しません。
  必要なときだけ [明示的な Job](../automation/examples/media-import/README.md) で実行します。

## dashboard

画面の構成と開発の手順は [dashboard の README](https://github.com/home-lab-ksera/dashboard#readme) にあります。

- Rollout 1 つ（busybox httpd）で静的ファイルを配るだけです。API は持ちません。
- `https://dashboard.internal.qroksera.com` の `/media/` は media-api へ、それ以外は dashboard へ振り分けます（[access.yaml](../manifests/apps/dashboard/access.yaml)）。PDF・動画のアップロードを通すため、この経路の本文の上限を 513MiB にしています（ClientSettingsPolicy）。
- api-hub（署名付き URL の発行と S3 の一覧、通知の確認・再試行）は別の Origin で呼びます。api-hub と RustFS の CORS は dashboard の Origin だけを許可します。
- 外部の CDN に依存しません。アセットはすべてイメージに含めます。

## home-camera

録画ファイルの扱いと隔離の手順は [home-camera の docs/state.md](https://github.com/home-lab-ksera/home-camera/blob/main/docs/state.md) にあります。

StatefulSet 1 つに、recorder（`--record`）と uploader（`--upload`）の 2 コンテナがあります。DB は使いません。

- recorder は RTSP を 1 時間ごとのファイルに分けて spool の PVC（NFS、100GiB）に書きます。録画する時間帯はアプリ側の設定です。
- uploader は完成したファイルを api-hub 経由で S3 に送り、S3 側のサイズを確かめてから spool から消します。
  送信後に spool 上で「動きがあった区間」を解析し、結果を録画の横に `.motion.json` として置きます（1時間の録画で数分）。
- CronJob `home-camera-summary`（毎日 09:30 JST、`--summary`）が、前の晩の動きの区間を文字だけで Slack に送ります。画像は送りません。
- spool の上限は 80GiB です。空きが足りなくなると、未送信のファイルは消さずに録画を止めます。
- 録画中に Pod やホストが止まると、書きかけのファイル（moov atom なし）が残り、`CameraPartialSegment` が出ます。
  対処は上の docs/state.md の隔離手順に従います。壊れたファイルや manifest を推測で作り直しません。

## market-collector

OCI の k3s で動きます。

取得の規則と表の定義は [market-collector の README](https://github.com/home-lab-ksera/market-collector#readme) にあります。

| リソース | 内容 |
|---|---|
| CronJob `market-collector-sp500` | JST 07:30、火〜土（米国の引け後） |
| CronJob `market-collector-nikkei225` | JST 17:30、月〜金（東証の引け後） |

どちらも、構成銘柄の一覧を取り直して DB `market` の `index_memberships` と突き合わせ、有効な全銘柄の日足を `daily_prices` に upsert します。

- 構成銘柄は S&P500 が英語版 Wikipedia の一覧、日経225 が日経の公開 CSV（月末時点のウエート一覧）です。日経の CSV は更新が月 1 回のことがあり、入れ替えの反映が遅れることがあります。
- 組み入れ・除外は、一覧に現れた日・消えた日（JST）を `added_on` / `removed_on` に記録します。正式な実施日ではありません。除外した銘柄の日足は消しません。
- 一覧の件数が想定（S&P500 は 490〜520、日経225 は 220〜230）を外れたら、取得元の形が変わったとみなし、同期も価格の取得もせずに失敗します。
- 日足の無い銘柄（初回と組み入れ直後）は過去 10 年分を取ります。それ以外は毎回直近 1 か月を取り直すため、失敗した回の分は次の回で埋まります。
- 価格は Yahoo Finance の非公式 API です。1 銘柄でも取れないと Job が失敗し、`KubernetesCronJobFailed` が通知します。ログの `failed:` の行に銘柄が出ます。
- 最後に直近 15 営業日の MVP 条件で銘柄を選び、該当があれば api-hub 経由で Slack（`C09DNN3S76D`）に通知します。
  条件は 15 日のうち 12 日以上上昇・15 日目の出来高が 1 日目の 1.25 倍以上・株価が 16 営業日前の終値から +20% 以上の 3 つすべてです。
  指数と取引日ごとに 1 通で、条件を満たしている間は毎日送ります。該当が無い日は送りません。
- Grafana のダッシュボード「05 株価 / 銘柄」で、銘柄ごとの終値・出来高・MVP 指標を見られます。
- 通信は取得元の 3 つのドメイン（`en.wikipedia.org`、`indexes.nikkei.co.jp`、`query1.finance.yahoo.com`）の 443 と、自宅の PostgreSQL・api-hub だけです（OCI の `allow-market-collector-https`、`allow-home-postgresql`、`allow-home-api-hub`）。取得元を足したら `allow-market-collector-https` にもドメインを足します。

```bash
kubectl -n sandbox create job "market-collector-manual-$(date +%Y%m%d%H%M%S)" --from=cronjob/market-collector-sp500
# 通知の経路（api-hub → Slack）だけを確かめる。テストの 1 通を送って終わる
kubectl -n sandbox create job "market-collector-notify-test-$(date +%Y%m%d%H%M%S)" --from=cronjob/market-collector-sp500 --dry-run=client -o json \
  | jq '.spec.template.spec.containers[0].env += [{"name": "NOTIFY_TEST", "value": "1"}]' | kubectl create -f -
kubectl -n sandbox logs -f job/<作った Job の名前>
```

## portfolio

自宅クラスタで動きます。取得の規則と表の定義は [portfolio の README](https://github.com/home-lab-ksera/portfolio#readme) にあります。

| リソース | 内容 |
|---|---|
| Rollout `portfolio` | `--serve`。dashboard の「資産」画面に API を返す |
| CronJob `portfolio-batch` | 毎日 08:30 JST。`--batch`。株式・為替の日足と分割、投信の基準価額を取り込み、定期購入を計上し、日次スナップショットを作り直す |
| Job `portfolio-migration` | PreSync hook。`--migrate` |

- DB は `portfolio` です。銘柄・売買・現金の入出金・定期購入・日次の資産スナップショットを持ちます。
- 株式は Yahoo Finance（`query1.finance.yahoo.com`）、投資信託は三菱UFJアセットマネジメント（`www.am.mufg.jp`）の公式チャートデータと楽天投信投資顧問（`www.rakuten-toushin.co.jp`）の基準価額 CSV から取ります。どちらも HTTPS の 443 です（`allow-portfolio-domains`）。
- 画面は dashboard の「資産」（`/portfolio`）で、Gateway が `dashboard.internal.qroksera.com/portfolio/api/` を portfolio の `/api/` に書き換えて転送します（HTTPRoute `portfolio-dashboard`）。
- 資産額は円建てで `portfolio_snapshots` に記録し、ドル建てはその日の USDJPY で換算して返します。
- 取得先の応答の形が変わった、または 1 銘柄でも取得に失敗すると、バッチの Job が終了コード 1 で失敗し、`KubernetesCronJobFailed` が通知します。

```bash
kubectl -n sandbox create job "portfolio-batch-manual-$(date +%Y%m%d%H%M%S)" --from=cronjob/portfolio-batch
kubectl -n sandbox logs -f job/<作った Job の名前>
```

## nature-remo

アプリの使い方とバックアップは [nature-remo の README](https://github.com/home-lab-ksera/nature-remo#readme) にあります。

Nature のクラウドが使えないときでも家電を操作できるようにする API サーバーです。保存した赤外線信号を、LAN 内の Remo 本体に Local API で送ります。
画面は dashboard の「リモコン」（`/remo`）で、Gateway が `dashboard.internal.qroksera.com/remo/api/` を nature-remo の `/api/` に書き換えて転送します（HTTPRoute `nature-remo-dashboard`）。
クラウドの障害時に使うため、dashboard と nature-remo のどちらが止まってもリモコンは使えません。

- 対象の Remo は [kustomization.yaml](../manifests/apps/nature-remo/kustomization.yaml) の `REMO_DEVICES` と、
  [access.yaml](../manifests/apps/nature-remo/access.yaml) の NetworkPolicy（`192.168.10.2:80`）の 2 か所に書きます。
  Remo の IP はルーターの DHCP 予約で固定します。`REMO_DEVICES` の `id` を変えると、登録済みのボタンと対応が取れなくなります。
- アプリにログインはありません。許可したネットワークからだけ届くよう、Gateway で送信元を絞っています（[アクセス経路](access.md#url)）。
- 信号は NFS の PVC の `buttons.json` に保存します。書き込みを 1 つに保つため replica 1 で、更新時は旧 Pod を止めてから新しい Pod を作ります（maxSurge 0）。
  PVC は ArgoCD が消さない設定（`Prune=false,Delete=false`）にしています。
- 送信は自動で再送しません。失敗と表示されても家電が動いていることがあるため、実物を確認します。
- エアコンなどの現在の状態は分かりません。登録した信号を送るだけです。

## rsshub

OCI の k3s で動きます。`rsshub.internal.qroksera.com` は OCI の Gateway から出し、自宅の Gateway からも中継します（[oci-relay](../manifests/access/oci-relay/rsshub.yaml)）。
自宅のアプリ（hitomi など）は自宅の Gateway の中継を通ります。

自作のルートの一覧は [RSSHub-private の CUSTOM_RSS.md](https://github.com/home-lab-ksera/RSSHub-private/blob/master/CUSTOM_RSS.md) にあります。

- Rollout `rsshub-private`（Service は `rsshub:1200`）と、キャッシュ用の `rsshub-redis` です。
- Redis は永続化なし、128MB で古いものから捨てる設定です。再起動するとキャッシュは空になります。
- Chromium を使う route のために、256Mi の `/dev/shm` を割り当てています。
- hitomi と hitomi-pdf は、内部 URL（`https://rsshub.internal.qroksera.com`）でフィードを取得します。

## blog

Eleventy で作った静的サイトを配信する Rollout です。

## cooklog

API・取り込みの規則・Slack の設定は [cookLog の README](https://github.com/home-lab-ksera/cookLog#readme) と [docs/slack-import.md](https://github.com/home-lab-ksera/cookLog/blob/main/docs/slack-import.md) にあります。

- Rollout 1 つ（`--serve`）で、HTTP API、取り込みの worker、Slack（Socket Mode）の受信を動かします。replica 1。旧 Pod を止めてから新しい Pod を作ります（maxSurge 0）。
- レシピと取り込みの依頼は DB `cooklog` にあります。migration は PreSync の Job（`--migrate`）です。
- 画面は dashboard の「レシピ」で、Gateway が `dashboard.internal.qroksera.com/cook/api/` を cooklog の `/api/` に書き換えて転送します（HTTPRoute `cooklog-dashboard`）。
- Slack のチャンネル `C0CDULTS7FX` に投稿された URL を取り込み、結果を api-hub 経由でスレッドに返します。受信の App-Level Token は Secret `cooklog-slack` です。
- 手で取り込むときは `kubectl -n sandbox exec "$(kubectl -n sandbox get pod -l app=cooklog -o jsonpath='{.items[0].metadata.name}')" -- /cooklog --import <url>` も使えます。
- 外への通信は、Slack とレシピサイトへの 443、api-hub:3000、PostgreSQL だけです。

## DB を復元したあと

[DB の復元](postgresql.md#復元) をしたら、次を確認します。

1. api-hub、cooklog、hitomi、media の migration Job が成功している。
2. 各キューの状態を Grafana か VMUI で見る（[キューの監視](observability.md#アプリのキュー)）。
3. 通知の sending / uncertain を一括で pending に戻したり、全件を再送したりしない。DB が巻き戻った分の重複通知は許容します。
4. home-camera の spool と S3 は DB と無関係なので、触りません。
