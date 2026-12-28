# PostgreSQL

共通 PostgreSQL は CloudNativePG の operator（`cnpg-system`）が管理する [Cluster postgresql-cnpg](../manifests/platform/shared-postgresql/postgresql-cnpg.yaml) です（`database` namespace、2 インスタンス）。
`k8s-worker2` と `k8s-control-plane` に 1 つずつ Pod と local-path の PVC を置き、ストリーミングレプリケーション（非同期）で自動フェイルオーバーします。
接続用の Service `postgresql` は primary の Pod だけを選びます。

## 接続

| 項目 | 値 |
|---|---|
| 接続先 | sandbox のアプリは `postgresql-pooler.database.svc:5432`（PgBouncer）、Harbor・Grafana・OCI のアプリは `postgresql.database.svc:5432` |
| DB | `registry`（Harbor）、`api_hub`、`hitomi`、`media`、`market`、`cooklog`（レシピ）、`portfolio`（資産） |
| role | アプリ共用の `app`（接続上限 80）、管理用の `postgres` |
| TLS | 必須。クライアントは `verify-full` で接続する |
| 接続できる Pod | database 内、Harbor、Grafana、sandbox でラベル `database.k8s-myhome.local/shared-postgresql: "true"` を持つ Pod、tailnet の proxy（OCI のアプリ）、cnpg-system（operator と Barman Cloud Plugin が instance manager の 8000 を見る）、observability の vmagent（メトリクス 9187） |

`app` は全 DB の所有者で、アプリ同士のデータは分離されていません。Grafana のデータソースも同じ `app` で、読み取り専用ではありません。

### アプリから使う

sandbox のアプリは次を使います（既存のアプリのマニフェストを写すのが早いです）。

- ConfigMap `application-postgresql`: `PGHOST`、`PGUSER`、`PGSSLROOTCERT`
- Secret `application-postgresql`: `PGPASSWORD`
- Secret `postgresql-ca` の `ca.crt` を `/etc/postgresql/ca.crt` に read-only で mount
- `PGDATABASE` に自分の DB 名、Pod にラベル `database.k8s-myhome.local/shared-postgresql: "true"`

### 接続数

サーバー全体で 100、`app` で 80 が上限です。現在の割り当ては次のとおりです（各マニフェストの `PGPOOL_MAX`）。

| 利用者 | 上限 |
|---|---|
| api-hub | 3 |
| media API / worker / 定期 Job | 3 / 2 / 各 2 |
| hitomi 収集 / hitomi-metrics | 2 / 1 |
| market-collector（sp500 / nikkei225） | 各 1 |
| cooklog | 2 |
| portfolio（serve / バッチ） | 2 / 1 |
| migration Job | 各 1 |
| Harbor | Pod ごとに 10 |
| Grafana（registry / market） | 5 / 2 |

Harbor の rollout 中は新旧の Pod が同時に接続します。replica や Job を足すときは、合計が 80 に収まるか確認します。
sandbox のアプリは Pooler を通るので、PostgreSQL 側の接続数は `default_pool_size`（20）に抑えられます。`PGPOOL_MAX` は Pooler へのクライアント接続数の上限です。

### PgBouncer（Pooler）

[postgresql-pooler.yaml](../manifests/platform/shared-postgresql/postgresql-pooler.yaml) が CloudNativePG の `Pooler` で PgBouncer を 1 つ動かします。
接続先は `postgresql-pooler.database.svc:5432` です。`poolMode: transaction` で、`max_prepared_statements` を有効にしているので sqlx の prepared statement も通ります。

- サーバー証明書は Cluster の `postgresql-server-tls` を使い回すため、`postgresql-pooler.database.svc` を証明書の DNS 名に含めています（[証明書](#証明書)）。
- 受信は [postgresql-pooler-networkpolicy.yaml](../manifests/platform/shared-postgresql/postgresql-pooler-networkpolicy.yaml) で、PostgreSQL に接続できる相手（sandbox のラベル付き Pod、Harbor、Grafana、CloudNativePG の operator）に絞っています。
- sandbox のアプリは ConfigMap `application-postgresql` の `PGHOST` で Pooler に接続します。
- `default_pool_size` は PostgreSQL 側への接続数の上限です。Pooler の `max_client_conn` は 200 で、各アプリの `PGPOOL_MAX` と合わせて調整します。

### 管理端末から

```bash
kubectl -n database get pods -l cnpg.io/cluster=postgresql-cnpg,cnpg.io/instanceRole=primary
kubectl -n database exec -it postgresql-cnpg-1 -c postgres -- psql -U postgres   # Pod 名は上で確認

kubectl -n database port-forward svc/postgresql 15432:5432 --address 127.0.0.1
kubectl -n sandbox get secret postgresql-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > /tmp/postgresql-ca.crt
psql "host=postgresql.database.svc hostaddr=127.0.0.1 port=15432 dbname=registry user=app sslmode=verify-full sslrootcert=/tmp/postgresql-ca.crt" -W
```

Grafana では、ダッシュボード「04 PostgreSQL / SQL」と Explore の `PostgreSQL / registry` から SQL を実行できます。
CNPG のメトリクスは `cnpg_collector_*` と `barman_cloud_cloudnative_pg_io_*` で、Grafana の PostgreSQL ダッシュボードでも見られます。

## 証明書

[postgresql-certificates.yaml](../manifests/infrastructure/security/cert-manager/postgresql-certificates.yaml) が cert-manager で次を作ります。

| Secret | 内容 |
|---|---|
| `cert-manager/postgresql-ca` | クラスタ内専用の CA（10 年） |
| `database/postgresql-server-tls` | サーバー証明書（1 年、期限の 30 日前に更新）。CNPG の `serverTLSSecret`。Pooler も同じ証明書を使う |
| `database`・`harbor`・`observability`・`sandbox` の `postgresql-ca` | 同じ CA の `ca.crt`。trust-manager の [Bundle](../manifests/infrastructure/security/cert-manager/postgresql-ca-bundle.yaml) が配る（`database` のものは CNPG の `serverCASecret`） |

CNPG はクライアント用の CA とレプリケーション用の証明書を自分で管理します（`database/postgresql-cnpg-ca`、`postgresql-cnpg-replication`）。
サーバー証明書の Secret には `cnpg.io/reload` ラベルが付いており、更新されると CNPG が各インスタンスに読み込ませます（再起動しません）。
Reloader はこの Secret を見ません。

DB を使う namespace を増やすときは、[postgresql-ca-bundle.yaml](../manifests/infrastructure/security/cert-manager/postgresql-ca-bundle.yaml) の `target.namespaceSelector` に足します。

読み込みを確かめる:

```bash
kubectl -n database get certificate postgresql-server -o jsonpath='{.status.notBefore}{"\n"}'
kubectl -n database logs postgresql-cnpg-1 -c postgres | grep server.crt | tail
```

## 初期化

Cluster は `initdb` で空のデータディレクトリから始まり、次のリソースで構成を宣言します（[postgresql-cnpg-databases.yaml](../manifests/platform/shared-postgresql/postgresql-cnpg-databases.yaml)）。

- DatabaseRole `postgresql-cnpg-app`: `app`（ログイン可、接続上限 80）。パスワードは Secret `postgresql-cnpg-app`（ESC の `postgresql.password`）
- Database 7 つ（`registry`、`api_hub`、`hitomi`、`media`、`market`、`cooklog`、`portfolio`）: 所有者は `app`
- superuser `postgres` のパスワードは Secret `postgresql-cnpg-superuser`（ESC の `postgresql.admin_password`）

DB を足すときは、[postgresql-cnpg-databases.yaml](../manifests/platform/shared-postgresql/postgresql-cnpg-databases.yaml) に Database リソースを足します。

### パスワードを変える

パスワードは Secret から DB に反映されます。

1. ESC の `postgresql.password`（`app`）または `postgresql.admin_password`（`postgres`）を新しい値にする。
2. ExternalSecret を [force-sync](secrets.md#値を変える) する（`postgresql-cnpg-app`、`postgresql-cnpg-superuser`、`application-postgresql`、`harbor-database-secret`、`grafana-postgresql`）。
3. CNPG が Secret の変更を読んで DB のパスワードを更新します（数十秒）。sandbox のアプリ、Grafana、Harbor は Reloader が再起動する（Harbor は DB の待機 init container が反映を待つ）。

1 から 3 の間は、アプリが DB に接続できないことがあります。

## バックアップ

[ObjectStore](../manifests/platform/shared-postgresql/postgresql-cnpg-backup.yaml) と Barman Cloud Plugin で、RustFS のバケット `postgresql-backups` に物理バックアップを取ります。

- WAL は常時アーカイブされ（gzip）、毎日 03:00 JST に [ScheduledBackup](../manifests/platform/shared-postgresql/postgresql-cnpg-backup.yaml) がベースバックアップを取ります（`postgresql-cnpg-daily`）。
- バックアップは primary で取ります（`backup.target: primary`）。スタンバイで取ると、書き込みが少ないときに WAL が切り替わらず、直後の復元ができないことがあるためです。
- 保持は 14 日です（ObjectStore の `retentionPolicy`）。任意の時刻に復元（PITR）できます。
- 認証は Secret `postgresql-cnpg-rustfs`（ESC の `rustfs.access_key` / `secret_key`）です。
- RustFS は PostgreSQL と同じホストの HDD なので、HDD ごと失うと戻せません。レシピだけは別に OCI の Object Storage へ置きます（[下記](#レシピの-oci-へのバックアップ)）。
- 26 時間バックアップが成功していないと `PostgreSQLBackupStale` が通知します（メトリクス `barman_cloud_cloudnative_pg_io_last_available_backup_timestamp`）。

手動で取る:

```bash
kubectl -n database apply -f - <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: postgresql-cnpg-manual-$(date -u +%Y%m%d%H%M%S)
spec:
  cluster:
    name: postgresql-cnpg
  method: plugin
  target: primary
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOF
kubectl -n database get backups
kubectl -n database logs postgresql-cnpg-1 -c plugin-barman-cloud --tail=20
```

## レシピの OCI へのバックアップ

レシピ（DB `cooklog`）だけは、自宅の HDD ごと失っても戻せるよう、OCI の Object Storage にも置きます（2026-12-04、ユーザーの判断。ほかの DB は外に出しません）。

- OCI の k3s の CronJob [cooklog-backup](../manifests/oci/platform/cooklog-backup/cronjob.yaml) が、毎月 1 日 04:10 JST に tailnet 経由で `pg_dump -Fc` を取り、バケット `cooklog-backup` に `cooklog-<UTC の日時>.dump` を置きます
- 認証は OCI のノードのインスタンス・プリンシパルで、鍵はありません。権限はそのバケットへの新規作成・一覧・読み取りだけです（上書き・削除はできない）。365 日より古いものはバケットのライフサイクルが消します
- 33 日成功していないと `CooklogBackupStale` が通知します
- 毎月 1 日 05:10 JST の CronJob [cooklog-restore-drill](../manifests/oci/platform/cooklog-backup/restore-drill.yaml) が、最新の dump を OCI の Object Storage から取り出して Pod 内の使い捨て PostgreSQL に戻し、表ごとの行数が dump と一致するか確かめます（[スクリプト](../manifests/oci/platform/cooklog-backup/restore-drill.sh)）。本番の DB には接続しません。失敗は `KubernetesCronJobFailed`、35 日間成功していなければ `CooklogRestoreDrillStale` が通知します
- 読み取り権限は、OCI のポリシー `cooklog-backup` にそのバケットのオブジェクトの読み取り（`read objects`）を足しています（[OCI のクラスタ](oci.md#リポジトリの外にある設定)）

戻すときは、管理者の権限（作業 PC のローカルの `oci-always-free` にある `oci_rest.py` か OCI の画面）で dump を取り出し、`pg_restore --clean --if-exists -d cooklog` で入れます。

## 復元訓練

CronJob [postgresql-cnpg-restore-drill](../manifests/platform/shared-postgresql/restore-drill-cnpg.yaml) が毎週日曜 04:30 JST に、
最新のバックアップから使い捨ての Cluster（`postgresql-cnpg-restore-drill`）を作って確かめます（[スクリプト](../manifests/platform/shared-postgresql/scripts/restore-drill-cnpg.sh)）。
本番の DB には接続せず、バックアップの読み取りだけを行います。

- 確かめること: 復元した Cluster が Ready になる、7 つの DB がある、各 DB に表がある（件数はログに出す）、`registry` の Harbor の起動ゲートの行がある。
- 失敗は `KubernetesCronJobFailed`、8 日間成功していなければ `PostgreSQLRestoreDrillStale` が通知します。
- 終わると Cluster・PVC・ServiceAccount を消します。

手動で実行する:

```bash
kubectl -n database create job "postgresql-cnpg-restore-drill-manual-$(date -u +%Y%m%d%H%M%S)" --from=cronjob/postgresql-cnpg-restore-drill
kubectl -n database logs -f job/<作った Job の名前>
```

訓練が確かめるのは「バックアップを空の Cluster に戻せること」までです。下の手順で使うアプリ側の確認は含みません。

## 復元

CNPG のバックアップから復元します。失うのは選んだ時刻以降の変更だけです。

1. DB に書き込むものを止める（api-hub、cooklog、media-api、media-worker、Harbor core / jobservice。CronJob は suspend）。
   OCI の `hitomi-monitor`、`market-collector-*` も止める。ArgoCD の selfHeal が戻すため、対象の Application の自動同期を一時的に止めるか、Git で replica を 0 にします。
2. `shared-postgresql` の自動同期を止め、Cluster と PVC を消す。

   ```bash
   kubectl -n database delete cluster postgresql-cnpg
   kubectl -n database delete pvc postgresql-cnpg-1 postgresql-cnpg-2
   ```

3. 同じ名前 `postgresql-cnpg` で、`bootstrap.recovery` の Cluster を作る。特定の時刻に戻すときは `recoveryTarget.targetTime` を指定する。
   復元の間は `spec.plugins`（barman-cloud の WAL アーカイバ）を外す。付けたままだと、宛先が空でないため `barman-cloud-check-wal-archive` が失敗する。
   復元後に Git の定義を同期して戻す。

   ```yaml
   apiVersion: postgresql.cnpg.io/v1
   kind: Cluster
   metadata:
     name: postgresql-cnpg
     namespace: database
   spec:
     # instances・imageName・storage・affinity・resources・certificates・superuserSecret などは
     # manifests/platform/shared-postgresql/postgresql-cnpg.yaml と同じ。
     bootstrap:
       recovery:
         source: origin
         recoveryTarget:
           targetTime: "2026-12-22T12:00:00Z"   # 省略すると最新の WAL まで
     externalClusters:
       - name: origin
         plugin:
           name: barman-cloud.cloudnative-pg.io
           parameters:
             barmanObjectName: postgresql-cnpg-backup
             serverName: postgresql-cnpg
   ```

   Ready になるまで待つ（`kubectl -n database get cluster postgresql-cnpg`）。WAL のアーカイブとバックアップが読めないと失敗します。
4. 表と行数、Harbor の起動ゲートの行を確認し、止めたものを戻す。
5. Git の Cluster 定義は `initdb` のままなので、自動同期を戻す前に Git の定義を復元後の状態に合わせます（`bootstrap` は作成時にだけ使われますが、ArgoCD の差分を避けるため）。

DB がバックアップの時点に戻るため、その後に送った通知がもう一度送られることがあります。これは許容しています。
アプリ側の確認は [アプリ一覧](apps.md#db-を復元したあと) を参照してください。

### Harbor の起動ゲート

Harbor の core と jobservice は、[待機スクリプト](../manifests/platform/harbor/scripts/wait-for-database.sh) が
`registry` DB の `platform_bootstrap.migration` に、[patch の `MIGRATION_GENERATION`](../manifests/platform/harbor/harbor-database-patch.yaml)
と同じ行を見つけるまで起動しません。空の DB で Harbor が勝手に初期化を始めるのを防ぐためです。

- 待機中は init container のログに `Waiting for PostgreSQL credentials, TLS, and verified Harbor restore` と出ます。
- この行はバックアップに含まれるため、復元すれば通ります。
- Harbor を空から始める場合だけ、行を手で作ります。

  ```sql
  -- registry DB で実行
  CREATE SCHEMA IF NOT EXISTS platform_bootstrap;
  CREATE TABLE IF NOT EXISTS platform_bootstrap.migration (
    application text NOT NULL, generation text NOT NULL, confirmed_at timestamptz NOT NULL DEFAULT now());
  INSERT INTO platform_bootstrap.migration (application, generation) VALUES ('harbor', '<MIGRATION_GENERATION の値>');
  GRANT USAGE ON SCHEMA platform_bootstrap TO app;
  GRANT SELECT ON platform_bootstrap.migration TO app;
  ```

## 版を上げる

minor は Renovate の PR で、`imageName` のタグを上げると CNPG が 2 台を順に切り替えます（短い接続断）。
major は `imageName` の major を上げると、CNPG が全インスタンスを止めて `pg_upgrade` でインプレース更新します（数分の停止。事前に手動バックアップを取る）。手順は [更新](updates.md#postgresql) を参照してください。
