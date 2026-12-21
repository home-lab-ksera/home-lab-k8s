# HDD（USB ケースの H/W RAID1）の中の 2 台の状態を見えるようにする

## いまの状態

- ホストからは `/dev/sda` が 1 台のディスク（`vendor=H/W RAID`、`model=RAID`、USB `0789:0230`）にしか見えない。
- RAID の片側が壊れてもホストからは分からず、ケースの LED とブザーだけが知らせる。
- `node_exporter` は `node_filesystem_readonly` / `device_error` と容量を見ているが、中の 2 台は見ていない。
- 2026-12-21 の調査では、ホストの `sudo -n smartctl -a /dev/sda` がパスワードなしでは実行できなかった。
  まだ SMART が読めるかどうかは確かめていない。

## 次にやること

1. ホストで次を 1 回実行し、SMART が読めるかと出力の形を確かめる（ユーザーが sudo のパスワードを入れる）。

   ```bash
   sudo smartctl -a /dev/sda
   ```

   USB ブリッジが SMART を通さない（`Unknown USB bridge` や `SMART support is: Unavailable`）なら、
   ケースの中の 2 台はホストから観測できない。その場合は「LED とブザーで見る」を docs に明記して終える。
2. 読める場合:
   - ホストの `node_exporter` の textfile collector に、`smartctl --json` から
     `smart_healthy`・`smart_reallocated_sectors`・`smart_pending_sectors`・`smart_temperature_celsius` を書く小さなタイマー（15 分ごと）を置く。
     既存の `apt_upgrades_pending` と同じ textfile の仕組みを使い、新しい exporter は足さない。
   - `scrape-config.yaml` の `host-node` の keep に `smart_` を足し、`SmartHealthDegraded`（warning）を alert-rules に足して
     promtool のテストを書く。
   - 手順を `docs/nodes.md` の HDD の節に書き、`docs/observability.md` の「監視していないもの」から RAID を外す。
3. 読めない場合:
   - `docs/nodes.md` の HDD の節に「ホストから中の 2 台は観測できない（ケースの LED とブザーで見る）」と、確かめたコマンドと結果を残す。
   - 監視の「監視していないもの」はそのまま。
