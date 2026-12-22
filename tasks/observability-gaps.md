# 監視の細部の穴を埋める（Alertmanager・HTTPRoute・CPU throttling）

## いまの状態

- Alertmanager（OCI）の `--storage.path=/alertmanager` は emptyDir で、Pod を作り直すと silence が消える。
- kube-state-metrics の custom resource state に HTTPRoute の `kube_httproute_parent_status_condition` はあるが、
  アラートが無く、`conditions[0]` の status だけを見る形なので Accepted と ResolvedRefs を区別できない。
  `docs/observability.md` の「監視していないもの」に「HTTPRoute ごとの状態」が残っている。
- kubelet の cAdvisor からは容量とファイルシステムだけを取っていて、CPU throttling は収集していない。

## 段階

1. Alertmanager の silence を永続化する
   - OCI に PVC（`local-path`、1Gi 程度）を作り、Deployment の `/alertmanager` に mount する。
   - port-forward で silence を 1 つ作り、Deployment を再起動しても残ることを確かめる。
   - `docs/observability.md` の Alertmanager の記述から「Pod の再作成で消える」を外す。
2. HTTPRoute ごとの状態をアラートにする
   - `manifests/platform/observability/kube-state-metrics.yaml` の HTTPRoute の設定を、条件ごとに
     `type` ラベルが付く形（例: `kube_httproute_parent_status_condition{type="Accepted"}`）に直す。
     実際のメトリクス出力（VMUI）で parent・condition・status の形を確かめてから決める。
   - `Accepted` か `ResolvedRefs` が False のときに鳴る warning アラート（例: `HTTPRouteNotAccepted`）を
     `alert-rules.yaml` に足し、`automation/tests/observability/` に promtool のテストを書く。
   - 既存の `GatewayNotProgrammed` と重複しない条件にする。`docs/observability.md` の未監視リストから HTTPRoute を外す。
3. CPU throttling を収集して見えるようにする
   - 自宅の `manifests/platform/observability/scrape-config.yaml` と OCI の
     `manifests/oci/observability/victoria-metrics.yaml` に、`/metrics/cadvisor` から
     `container_cpu_cfs_periods_total`・`container_cpu_cfs_throttled_periods_total`・
     `container_cpu_cfs_throttled_seconds_total` を取る job を足す（kubelet への接続と権限は既存の job と同じ）。
   - まずは Grafana のダッシュボード（「01 全体概要」か「06 振り返り（7 日）」）に panel を足して 1 週間見る。
   - throttling 率の高い状態が続くときに鳴らす warning アラート（例: `ContainerCPUThrottled`）を、
     実測を見てから閾値・継続時間を決めて追加する。promtool のテストも書く。
   - ダッシュボードは `manifests/platform/observability/config/` の JSON を直し、UI では編集しない。

## 検証

- `automation/scripts/ci/validate.sh`（promtool test rules を含む）
- Alertmanager を再起動して silence が残ること
- VMUI で新しいメトリクスが取れていること、Grafana の panel とダッシュボードが表示されること
