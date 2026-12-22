# 基盤の Pod ログと OCI の Pod ログを Loki に集める

## いまの状態

- Loki（OCI、保持 7 日、PVC 20Gi）に入る Pod ログは、自宅の Alloy が Kubernetes API 経由で集める `sandbox` の分だけ。
- 自宅の Alloy は `observability` の Deployment 1 つで、`discovery.kubernetes` の namespace は `sandbox` に限っている
  （API サーバー経由の負荷を避けるため）。
- OCI のクラスタには Pod ログを集める仕組みが無く、OCI の sandbox アプリと監視自身のログは `kubectl logs` で見る。
- ノードの journald と API サーバーの監査ログは、DaemonSet の `alloy-node` が集めるようになっている（#407）。

## 決めること

- 対象の namespace: 基盤の Pod をどこまで入れるか（`argocd`、`cert-manager`、`external-secrets-system`、`harbor`、
  `observability`、`database`、`rustfs`、`nginx-gateway`、`metallb-system`、`tailscale`、`kube-system`）。
  `kube-system` の Cilium や Hubble など量の多いものを除くか。まず 1 週間集めて Loki の取り込み量と容量を見てから決める。
- 保持期間と PVC の大きさ。いまの 7 日・20Gi で足りるか、Loki の `ingestion_rate_mb` の上限に収まるか。

## 段階

1. 自宅の基盤 Pod のログ
   - `manifests/platform/observability/config/config.alloy` の `discovery.kubernetes` の namespace を広げる。
   - Grafana Explore で `{namespace="argocd"}` などを引けること、Loki の取り込み量とディスク使用量を確かめる。
   - 量が多すぎる namespace は除外する。`docs/observability.md` の「ログ」節を直す。
2. OCI のクラスタの Pod ログ
   - OCI の `observability` に Alloy（Deployment、API discovery、`loki.write` はクラスタ内の Loki へ）を足す。
   - `manifests/oci/observability/loki-networkpolicy.yaml` の受信許可に Alloy を足す。
   - `oci-observability` の Application に含め、Grafana で OCI の `namespace` を引けることを確かめる。
3. 文書とダッシュボード
   - `docs/observability.md` の「ログ」節を更新する。
   - Grafana「02 アプリ・ログ」が sandbox 以外も選べるよう、必要なら `workload-rules.yaml` を調整する。

## 検証

- `automation/scripts/ci/validate.sh`
- 自宅・OCI の各 namespace の Pod ログが Grafana の Explore で引けること
- Loki のディスク使用量が PVC と保持期間に収まっていること（`kubectl` で PVC の使用量と Loki のログを確認）
