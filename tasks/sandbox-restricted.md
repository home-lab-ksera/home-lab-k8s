# sandbox の Pod Security を restricted に上げる

## いまの状態

- `manifests/core/namespaces.yaml` の `sandbox` は `enforce: baseline`、`audit` / `warn` は `restricted`。
- 自作アプリの Pod はほぼ restricted の条件（`runAsNonRoot`、`seccompProfile: RuntimeDefault`、
  `allowPrivilegeEscalation: false`、`capabilities.drop: [ALL]`）を満たしている。
- 例外は `hitomi-monitor`（`manifests/apps/hitomi/manifest.yaml`）の Selenium sidecar で、
  `securityContext` を持たず root で動く前提。コメントで「Selenium sidecar は対象外」としている。
- Harbor の Trivy は無効（常駐 Pod と約 1.6GiB の脆弱性 DB を削減するため）。
  代わりに共通の publish workflow（`.github/workflows/publish-harbor.yml`）が Trivy を
  `continue-on-error` の報告のみで動かしている。
- API サーバーの監査ログは Metadata レベルで取っているが、Loki には送っていない（`infra-logs-loki.md` で扱う）。

## 決めること

- Selenium sidecar を restricted で動かせるか。selenium/standalone-chromium を非 root・
  `allowPrivilegeEscalation: false`・capabilities drop で動かせるか試す。
  動かせない場合は、次のどちらかを選ぶ。
  - `hitomi-monitor` を別の namespace（例: `sandbox-browser`、enforce baseline）に移し、`sandbox` は restricted にする。
  - `sandbox` は baseline のままとし、例外を docs に明記する。
- Trivy の報告のみを強くするか。HIGH/CRITICAL の修正可能な脆弱性で publish を止める（`exit-code: 1`）と、
  ベースイメージの更新まで公開が止まる。止める対象と severity を決める。

## 段階

1. 現状の違反を確かめる
   - `sandbox` の全 workload（Deployment・StatefulSet・CronJob・Job）のコンテナが restricted を満たすか、
     マニフェストとクラスタの audit/warn の出力で確認する。見落とし（Pod 単位の securityContext 依存など）を洗い出す。
2. Selenium sidecar の扱いを決めて直す
   - 非 root で動かせるなら `securityContext` を足す（`runAsNonRoot`、`allowPrivilegeEscalation: false`、
     `capabilities.drop: [ALL]`、`seccompProfile: RuntimeDefault`）して収集が成功することを確かめる。
   - 動かせないなら上で選んだ方式に合わせてマニフェストを変える。
3. `sandbox` の enforce を restricted に上げる
   - `namespaces.yaml` の `sandbox` の `enforce` を `restricted` にする。
   - 全アプリをロールアウトし、Pod が拒否されずに起動すること、CronJob が動くことを確かめる。
   - `docs/architecture.md` の Namespace 表の Pod Security を更新する。
4. Trivy の報告の扱いを決める
   - 報告のみのままなら、結果の見方（workflow のログ）を `docs/app-delivery.md` に書く。
   - 止めるなら、`publish-harbor.yml` の `exit-code` と `continue-on-error` を見直し、
     検証方法（意図的に古いイメージで落ちること）を確かめる。共通 workflow の変更は main への push で確かめる。

## 検証

- `automation/scripts/ci/validate.sh`（admission policy の検査を含む）
- `sandbox` の全 Pod が restricted で起動し、`hitomi-monitor` の収集が成功すること
- 文書の更新（`docs/architecture.md`、`docs/app-delivery.md`、`docs/observability.md` の監査ログの記述）
