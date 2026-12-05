# ネットワークの計画（残り: 自宅の api-hub の外向き）

自宅と OCI の通信の制限は、ほぼ [NetworkPolicy](../docs/network-policy.md) の形になった。残りは自宅の api-hub の外向きをドメインで絞ることだけ。終わったらこのファイルを消す。

## 残っていること

- 自宅の api-hub は、今は `allow-public-web`（外部の 80 / 443）で外に出ている。宛先は Slack（`https://slack.com`）だけの見込み
- 自宅で監査モードを使うと、自宅の全部の制限が止まるので使わない。代わりに、DNS のルールだけの CiliumNetworkPolicy（[core/fqdn-egress.yaml](../manifests/core/fqdn-egress.yaml) の `api-hub-dns-visibility`）で問い合わせを記録している（2026-12-05 から）
- 夜の処理（通知の多い時間帯）を一通り含めて記録を見たら:
  1. `hubble_dns_queries_total{site="home",source="sandbox/api-hub"}` からドメインを決める（`slack.com`、ファイルの upload なら `files.slack.com` など）
  2. `api-hub-dns-visibility` に `toFQDNs` を足して名前を変え、`allow-public-web` から api-hub を外す。`test_web_permission_does_not_open_private_network_or_other_ports` も直す
  3. 反映後に Slack への通知が届くこと、`NetworkPolicyDrops` が出ないことを確かめる
  4. docs/network-policy.md の表を直し、このファイルを消す
