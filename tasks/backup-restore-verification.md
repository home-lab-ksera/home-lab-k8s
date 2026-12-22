# バックアップの復元確認を埋める

## いまの状態

- 日次の `pg_dumpall`（`postgresql-backup`）と週次の復元訓練（`postgresql-restore-drill`）は既にあり、
  訓練の失敗は `KubernetesCronJobFailed`、停止は `PostgreSQLRestoreDrillStale` で通知する。
  訓練は全 DB の表と行数を dump と突き合わせる。
- レシピ（`cooklog`）の OCI Object Storage への月次バックアップ（`cooklog-backup`）は `CooklogBackupStale` だけで、
  取り出して復元できるかは確かめていない。バケットの権限は新規作成と一覧だけで、ノードからは読み出せない。
- `docs/observability.md` の「監視していないもの」に「バックアップが実際に復元できるか」が残っているが、
  自宅の DB については復元訓練の追加で古くなっている。

## やること

1. `docs/observability.md` の「監視していないもの」を実態に合わせる。
   自宅の DB は復元訓練で確かめていること、未確認なのは OCI の `cooklog` バックアップと、
   復元後のアプリ側の動作であることを書く。
2. OCI の `cooklog` バックアップの復元確認の方法を決める。
   - 案 A（手動演習）: 作業 PC で管理者権限を使って dump を取り出し、`pg_restore --clean --if-exists` で
     使い捨ての PostgreSQL に戻して `pg_restore -l` と表の行数を確かめる手順を 1 回実行し、
     手順と結果を `docs/postgresql.md` に書く。読み出し権限は増やさない。頻度は年 1 回か、復元手順を変えたとき。
   - 案 B（自動化）: OCI に復元訓練用の Job を置き、バケットの読み出し権限を持つ動的グループ／ポリシーを足して
     毎月確かめる。読み出し権限が増えるので、最小権限の方針と引き換えになる。
   - 決めること: A か B か。B を選ぶならポリシーの範囲（対象バケットの読み出しと一覧だけ）。
3. 案 B を選んだ場合だけ、`cooklog-backup` の dump を戻して行数を比べる訓練を追加し、
   失敗・停滞のアラートと promtool のテストを足す。案 A なら手順の確認だけで終える。

## 検証

- `automation/scripts/ci/validate.sh`（promtool のテストを含む）
- 手動で `postgresql-restore-drill` の Job を 1 回実行し、ログの表・行数が一致すること
- 案 A なら作業 PC で復元手順を 1 回通し、結果を `docs/postgresql.md` に残す
