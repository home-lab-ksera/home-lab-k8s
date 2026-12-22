# バックアップの復元確認を埋める

## 決定

OCI の `cooklog` バックアップの復元確認は、自動（案 B）にする。
OCI のポリシー `cooklog-backup` にバケット `cooklog-backup` のオブジェクトの読み取り（`read objects`）を足し、
OCI の k3s の CronJob `cooklog-restore-drill` が毎月 1 日 05:10 JST に最新の dump を戻して行数を確かめる。

## 実装済み

- `manifests/oci/platform/cooklog-backup/restore-drill.yaml` と `restore-drill.sh`
- 行数を比べる訓練の失敗は `KubernetesCronJobFailed`、停滞は `CooklogRestoreDrillStale`（promtool のテスト付き）
- NetworkPolicy `allow-cooklog-backup-object-storage` に `cooklog-restore-drill` を追加
- `docs/postgresql.md`・`docs/oci.md`・`docs/network-policy.md`・`docs/observability.md` を更新

## 残り（手動）

1. OCI のポリシー `cooklog-backup` に、動的グループ `oci-k8s-nodes` の `read objects` を足す
   （`ksera524/oci-always-free` の `oci_rest.py` か OCI の画面。Git の外）。
2. マージ後に `scripts/oci-kube.sh -n sandbox create job "cooklog-restore-drill-manual-$(date -u +%Y%m%d%H%M%S)" --from=cronjob/cooklog-restore-drill`
   を 1 回実行し、ログの表と行数が一致すること。成功を確かめたらこの計画を消す。

## 検証

- `automation/scripts/ci/validate.sh`（promtool のテストを含む）
- 手動で実行した Job のログで、`OK: ... tables, ... rows restored and matched` が出ること
