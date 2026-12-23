#!/bin/sh
# 週次の復元訓練。最新の CNPG のバックアップから使い捨ての Cluster を作り、主要な DB が戻ることを確かめる。
# 本番の DB には接続せず、バックアップの読み取りだけを行う。
set -eu

NS=database
CLUSTER=postgresql-cnpg-restore-drill
SOURCE_SERVER=postgresql-cnpg
IMAGE=ghcr.io/cloudnative-pg/postgresql:18.7-system-trixie

cleanup() {
  kubectl -n "$NS" delete cluster "$CLUSTER" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pvc "${CLUSTER}-1" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete serviceaccount "$CLUSTER" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

# 前回の失敗などで残ったものがあれば消してから始める。
kubectl -n "$NS" delete cluster "$CLUSTER" --ignore-not-found --wait=true --timeout=180s >/dev/null 2>&1 || true
kubectl -n "$NS" delete pvc "${CLUSTER}-1" --ignore-not-found >/dev/null 2>&1 || true
kubectl -n "$NS" delete serviceaccount "$CLUSTER" --ignore-not-found >/dev/null 2>&1 || true

kubectl apply -f - <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: ${CLUSTER}
  namespace: ${NS}
spec:
  instances: 1
  # 復元中も本番と同じ NetworkPolicy の対象にする。
  inheritedMetadata:
    labels:
      app.kubernetes.io/name: postgresql
  imageName: ${IMAGE}
  storage:
    storageClass: local-path
    size: 10Gi
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      cpu: "1"
      memory: 1Gi
  bootstrap:
    recovery:
      source: origin
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: postgresql-cnpg-backup
          serverName: ${SOURCE_SERVER}
EOF

echo "復元用の Cluster が Ready になるのを待ちます"
kubectl -n "$NS" wait --for=condition=Ready "cluster/${CLUSTER}" --timeout=900s

POD="${CLUSTER}-1"
psql() {
  db="$1"
  query="$2"
  kubectl -n "$NS" exec "$POD" -c postgres -- psql -X -At -U postgres -d "$db" -c "$query"
}

echo "サーバー: $(psql postgres 'show server_version')"
echo "リカバリ状態: $(psql postgres 'select pg_is_in_recovery()')"

failed=0
for db in registry api_hub hitomi media market cooklog portfolio; do
  exists="$(psql postgres "select 1 from pg_database where datname='$db'")"
  if [ "$exists" != "1" ]; then
    echo "NG: データベース $db がありません"
    failed=1
    continue
  fi
  tables="$(psql "$db" "select count(*) from pg_tables where schemaname not in ('pg_catalog','information_schema')")"
  echo "DB $db: 表 $tables"
  if [ "$tables" -lt 1 ]; then
    echo "NG: データベース $db に表がありません"
    failed=1
  fi
done

generation="$(psql registry "select generation from platform_bootstrap.migration where application='harbor'")"
if [ -z "$generation" ]; then
  echo "NG: Harbor の起動ゲートの行がありません"
  failed=1
else
  echo "Harbor の起動ゲート: $generation"
fi

if [ "$failed" -ne 0 ]; then
  exit 1
fi
echo "復元訓練に成功しました"
