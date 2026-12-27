# AGENTS.md

## 前提
- 応答・コードコメントは日本語を優先。
- 実行フローの正は `Makefile` と `automation/scripts/run.sh`。`automation/*/README.md` と食い違ったらスクリプトを優先し、README を直す。
- GitOps が正。Kubernetes リソース変更は原則 `manifests/`、`automation/` はローカル bootstrap / 運用スクリプト用。
- `tasks/` には進行中の計画を置く（なければ空）。計画には未実装の path や名前が含まれる場合がある。実装や挙動確認では現行 repo の実体を優先し、その計画の作業をするときだけ計画の文脈を使う。終わった計画は消す（経緯は git の履歴に残る）。

## 重要パス
- 現行 bootstrap 入口: `make bootstrap`（実体: `automation/scripts/run.sh bootstrap` -> `automation/platform/platform-deploy.sh`）。root `Application` は `manifests/bootstrap/app-of-apps.yaml`。
- ドキュメント入口: `docs/README.md`（現在の構成と手順だけを書く。経緯は書かない）
- 配置規約・Application 一覧・Sync Wave: `docs/gitops.md`
- bootstrap: `docs/bootstrap.md`、検証: `docs/validation.md`
- ArgoCD 設定: `manifests/platform/argocd-config/`
- 現行ユーザーアプリ定義: `manifests/bootstrap/applications/user-apps/*.yaml`
- 現行実アプリ: `manifests/apps/<app>/`
- 計画: `tasks/`（進行中のものだけ。現行の実体は repo を優先）

## マニフェスト規約
- `bootstrap/` には Root/Application 定義のみを置き、`core/` に ArgoCD `Application` を置かない。
- 現行 repo に新規アプリを追加する場合は `manifests/apps/<app>/` と `manifests/bootstrap/applications/user-apps/<app>-app.yaml` をセットで追加する。
- アプリの HTTPRoute は `manifests/apps/<app>/access.yaml` に置き、アプリと同じ Application で管理する。Gateway・DNS・基盤の経路は `manifests/access/`。
- cert-manager 系リソースは `manifests/infrastructure/security/cert-manager/` に集約し、Gateway 配下は Gateway/HTTPRoute/TLSPolicy などルーティング系のみ置く。
- ExternalSecret 定義は `manifests/platform/secrets/external-secrets/` に集約する。
- `.sh` からの `kubectl apply` はブートストラップ最小限のみ。最終状態は ArgoCD 管理に戻す。
- `app-of-apps.yaml` や sync wave を変えたら `docs/gitops.md` の Application 一覧も更新する。
- クラスタ間のつながり・入口・置き場所など構成を変えたら、構成図 `cluster-diagram.html`（図と下の説明カード、日付）も直す。

## 実行コマンド
- 初期設定: `cp automation/settings.toml.example automation/settings.toml`
- 全体/個別: `make all`, `make phase1`, `make phase2`, `make bootstrap`, `make phase5`。
- 保守: `make host-auto-install`, `make containerd NODE=<node> VERSION=<版>`
- Talos と Kubernetes の版は `manifests/platform/tuppr/talos-upgrade.yaml` と `kubernetes-upgrade.yaml` の CR だけが正（Renovate が PR、マージ後に Tuppr が日曜のメンテナンス時間に適用）。worker はクラスタのノード一覧から求める。
- `make add-runner REPO=<name>` は GitHub-hosted runner + Tailscale OIDC の workflow を生成する。GitHub API で公開範囲・既定ブランチを取得し、private repo は4つの repository Secrets を非表示入力または環境変数から登録する。生成されるのは共通 workflow `.github/workflows/publish-harbor.yml` を呼ぶ雛形で、各アプリリポジトリに commit する（このリポジトリでは追跡しない）。
- `make all` と `make phase1` は `sudo` 前提。`make all` は `phase1 -> phase2 -> bootstrap -> phase5` の順に実行する。実行ログは `automation/run.log`。

## 検証
- CI 相当: `automation/scripts/ci/validate.sh`
- `validate.sh` は actionlint、setup / 監視レポート / GitOps 検証 / PostgreSQL の回帰テスト、アラートルールの `promtool test rules`、shellcheck、yamllint、GitOps 参照・登録チェック、全 `manifests/**/kustomization.yaml` の Kustomize + kubeconform、admission policy の検査（kyverno CLI）、consistency check を実行する。
- `automation/scripts/ci/gitops-check.py` はローカル Application の HEAD / source path / directory.include と、アプリの所有定義・bootstrap Kustomize への登録漏れを検証する。directory.include は現行構成の単一ファイル指定のみ対応。
- 個別確認: `shellcheck -S error -x automation/scripts/<file>.sh`, `yamllint -f parsable -c .yamllint.yml manifests/<dir-or-file>`, `kustomize build manifests/<kustomize-dir>`
- `make phase5` はホストの `talosctl` で kubeconfig を取得し直し（`talosctl kubeconfig`）、`cluster-check.sh` で Node・Pod・ArgoCD の状態を確認する。CI または `VERIFY_SKIP_SSH=true` ではライブ検証をスキップして終了する。

## CIで落ちる既知条件
- `manifests/bootstrap/**` の `targetRevision` は `HEAD` を維持する。`main` は不可。
