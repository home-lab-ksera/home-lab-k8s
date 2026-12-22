# 基盤の Pod ログ・journald・監査ログを Loki に集める

## いまの状態

- Loki（OCI、保持 7 日、PVC 20Gi）に入るのは、自宅の Alloy が Kubernetes API 経由で集める `sandbox` の Pod ログだけ。
- 自宅の Alloy は `observability` の Deployment 1 つで、`discovery.kubernetes` の namespace は `sandbox` に限っている。
  API サーバー経由の負荷を避けるため（`config.alloy` のコメント）。
- OCI のクラスタにはログを集める仕組みが無く、OCI の sandbox アプリと監視自身のログは `kubectl logs` で見る。
- ノードの journald と API サーバーの監査ログ（control-plane の `/var/log/kubernetes/audit/audit.log`、Metadata レベル）は集めていない。

## 決めること

- 対象の namespace: 基盤の Pod をどこまで入れるか（`argocd`、`cert-manager`、`external-secrets-system`、`harbor`、
  `observability`、`database`、`rustfs`、`nginx-gateway`、`metallb-system`、`tailscale`、`kube-system`）。
  `kube-system` の Cilium や Hubble など量の多いものを除くか。まず 1 週間集めて Loki の取り込み量と容量を見てから決める。
- 保持期間と PVC の大きさ。いまの 7 日・20Gi で足りるか、Loki の `ingestion_rate_mb` の上限に収まるか。
- Alloy を自宅の Deployment のまま広げるか、ノードごとの DaemonSet に移すか（journald を取るなら DaemonSet が要る）。

## 段階

1. 自宅の基盤 Pod のログ
   - `manifests/platform/observability/config/config.alloy` の `discovery.kubernetes` の namespace を広げる。
   - Grafana Explore で `{namespace="argocd"}` などを引けること、Loki の取り込み量とディスク使用量を確かめる。
   - 量が多すぎる namespace は除外する。`docs/observability.md` の「ログ」節を直す。
2. OCI のクラスタの Pod ログ
   - OCI の `observability` に Alloy（Deployment、API discovery、`loki.write` はクラスタ内の Loki へ）を足す。
   - `manifests/oci/observability/loki-networkpolicy.yaml` の受信許可に Alloy を足す。
   - `oci-observability` の Application に含め、Grafana で OCI の `namespace` を引けることを確かめる。
3. journald
   - 自宅の 2 ノードと OCI の 2 ノードに Alloy の DaemonSet を置き、`loki.source.journal` で journal を読む。
   - hostPath で `/var/log/journal` を read-only で mount し、`/etc/machine-id` も読む。
     コンテナのユーザーが journal を読めるよう `supplementalGroups`（`systemd-journal` の GID）を設定する。
   - `node` ラベルを付け、`docs/observability.md` と `docs/nodes.md` の該当箇所を更新する。
   - hostPath を使うため、この DaemonSet の namespace は Pod Security の baseline のままにする。
4. API サーバーの監査ログ
   - control-plane の `/var/log/kubernetes/audit` を read-only で mount し、Alloy から別のラベル（例: `job="audit"`）で送る。
   - 監査ログは Metadata レベルで本文や Secret の値は含まない。取り込み量と保持 7 日での量を確かめる。
5. 文書とダッシュボード
   - `docs/observability.md` の「ログ」「監視していないもの」を更新する。
   - Grafana「02 アプリ・ログ」が sandbox 以外も選べるよう、必要なら `workload-rules.yaml` を調整する。

## 検証

- `automation/scripts/ci/validate.sh`
- 自宅・OCI の各 namespace と両ノードの journald、監査ログが Grafana の Explore で引けること
- Loki のディスク使用量が PVC と保持期間に収まっていること（`kubectl` で PVC の使用量と Loki のログを確認）
