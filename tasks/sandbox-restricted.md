# sandbox の Pod Security を restricted に上げる

## 決定

- `hitomi-monitor`（Selenium sidecar を含む）は別の namespace `sandbox-browser`（enforce baseline）に移し、
  `sandbox` は enforce restricted にする。Selenium sidecar の非 root 化は試さない。
- Trivy は HIGH/CRITICAL の修正可能な脆弱性で publish を止める（`exit-code: 1`、`continue-on-error` を外す）。

## いまの状態

- `manifests/core/namespaces.yaml` の `sandbox` は `enforce: baseline`、`audit` / `warn` は `restricted`。
- 自作アプリの Pod はほぼ restricted の条件（`runAsNonRoot`、`seccompProfile: RuntimeDefault`、
  `allowPrivilegeEscalation: false`、`capabilities.drop: [ALL]`）を満たしている。
- 例外は `hitomi-monitor`（`manifests/apps/hitomi/manifest.yaml`）の Selenium sidecar で、
  `securityContext` を持たず root で動く前提。
- Harbor の Trivy は無効（常駐 Pod と約 1.6GiB の脆弱性 DB を削減するため）。
  共通の publish workflow（`.github/workflows/publish-harbor.yml`）が Trivy を `continue-on-error` の報告のみで動かしている。
- API サーバーの監査ログは Loki に送っている（#407）。

## 段階

1. 現状の違反を確かめる
   - `sandbox` の全 workload のコンテナが restricted を満たすか、マニフェストとクラスタの audit/warn で確認する。
2. `hitomi-monitor` を `sandbox-browser` に移す
   - `namespaces.yaml` に `sandbox-browser`（enforce baseline、audit / warn restricted）を追加する。
   - `manifests/apps/hitomi/manifest.yaml` の CronJob `hitomi-monitor` を `sandbox-browser` に置く。
   - `sandbox-browser` に必要なものを写す: `application-postgresql`・`postgresql-ca`・`slack`・`harbor-registry` の Secret
     （ExternalSecret と Certificate の追加）、PostgreSQL の接続許可、自宅 api-hub・OCI Gateway・外部 80/443 の NetworkPolicy、
     ArgoCD の Project の destination。
   - `hitomi-monitor` の収集が成功することを確かめる。
3. `sandbox` の enforce を restricted に上げる
   - `namespaces.yaml` の `sandbox` の `enforce` を `restricted` にする。
   - 全アプリをロールアウトし、Pod が拒否されずに起動すること、CronJob が動くことを確かめる。
   - `docs/architecture.md` の Namespace 表の Pod Security を更新する。
4. Trivy で公開を止める
   - `publish-harbor.yml` の `continue-on-error` を外し、`--exit-code 1` にする（HIGH/CRITICAL・修正可能のみ）。
   - 共通 workflow の変更は main への push（空の commit でよい）で公開まで確かめる。

## 検証

- `automation/scripts/ci/validate.sh`（admission policy の検査を含む）
- `sandbox` の全 Pod が restricted で起動し、`sandbox-browser` の `hitomi-monitor` の収集が成功すること
- 文書の更新（`docs/architecture.md`、`docs/app-delivery.md`、`docs/apps.md`）
