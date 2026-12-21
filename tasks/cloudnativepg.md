# PostgreSQL を CloudNativePG に移す

## 目的

共通 PostgreSQL（`database/postgresql-0`）の運用（バックアップ、復元、版の更新、フェイルオーバー）を自作の StatefulSet・Job から
CloudNativePG の operator に任せる。既製の仕組みを優先する方針に沿って、自作の仕組みを減らす。

## いまの状態

- 単一の StatefulSet（replica 1、local-path の PVC `data-postgresql-0` 10Gi、`k8s-worker2` に固定）。
- DB は `api_hub`、`hitomi`、`media`、`cooklog`、`market`、Harbor の `registry`。
- 接続先は `database/postgresql` Service、CA は `postgresql-ca` Secret、認証は `application-postgresql`（ESC 由来）。
- バックアップは日次の `pg_dumpall`（NFS の `postgresql-backup`）、日曜に復元訓練。レシピ（cooklog）は月 1 回 OCI の Object Storage にも置く。
- ノードは 2 台だが local-path の PV は worker2 に固定。worker2 が落ちると PostgreSQL は止まる。

## 決めること

- インスタンス数: いまのノードとストレージでは 1 インスタンス（レプリカなし）。2 インスタンスにするなら
  NFS か、両ノードに載るストレージ（Longhorn などは置かない方針なら NFS）を CNPG が扱えるか確かめる。
- バックアップ: CNPG の `barmanObjectStore`（RustFS の S3 バケット）にするか、既存の `pg_dumpall` を残すか。
  RustFS は同じ HDD なので別媒体の保護にはならない。PITR が要るかどうかで決める。
- 接続の互換: アプリの接続先（`postgresql` Service、TLS の CA、ユーザー `app`）を変えずに済ませる。
  CNPG が作る `*-rw` Service を `postgresql` にする patch か、`postgresql` を alias にする。
- Harbor の `registry` DB とユーザー（Harbor が自分で作るロールを含む）をどう移すか。

## 段階

1. CNPG の chart を `manifests/platform/` の Application として追加し、既存 PostgreSQL と並べて別名（例: `postgresql-cnpg`）で
   空の Cluster を立てる。operator と Cluster が ArgoCD で Healthy になることを確かめる。
2. 移行手順を `docs/postgresql.md` に書く: 書き込みを止める → `pg_dumpall` → CNPG に流し込む → 接続先を切り替える →
   アプリの migration Job と各アプリの動作を確かめる。
3. 切り替え後、既存の StatefulSet・backup・restore-drill の Job を消し、CNPG のバックアップと復元訓練に置き換える。
   アラート（`PostgreSQLBackupStale`、`PostgreSQLRestoreDrillStale`）も CNPG のメトリクスに合わせる。
4. `docs/postgresql.md`・`docs/architecture.md`・`docs/storage.md`・`cluster-diagram.html` を更新する。

## 検証

- `make validate`（chart の CRD と admission）
- 一時的な復元（dump からの移行と、CNPG のバックアップからの復元）
- 切り替え後に `postgresql-restore-drill` 相当の確認が通ること
