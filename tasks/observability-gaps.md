# Alertmanager の silence を永続化する

## いまの状態

- HTTPRoute ごとの状態のアラート（`HTTPRouteNotReady`）と CPU throttling の収集・ダッシュボードは #405 で実装済み。
- Alertmanager（OCI）の `--storage.path=/alertmanager` は emptyDir で、Pod を作り直すと silence が消える。

## やること

1. OCI に PVC（`local-path`、1Gi）`alertmanager-data` を作り、Deployment の `/alertmanager` に mount する（実装済み）。
2. port-forward で silence を 1 つ作り、Deployment を再起動しても残ることを確かめる。
3. 確かめられたらこの計画を消す。

## 検証

- `automation/scripts/ci/validate.sh`
- Alertmanager を再起動して silence が残ること
