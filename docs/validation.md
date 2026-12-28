# 検証と CI

## 静的検証

CI とローカルで同じ [validate.sh](../automation/scripts/ci/validate.sh) を使います。

```bash
make validate          # Docker 内の専用 toolchain で実行（ホストに何も入れなくてよい）
make validate-local    # 必要な CLI を導入済みの環境で直接実行
```

`make validate` は [Dockerfile](../automation/toolchain/Dockerfile) からイメージを作り、手元と同じ UID で実行します。
イメージが作成済みなら、次でも実行できます。

```bash
docker run --rm -v "$PWD":/work -w /work k8s-myhome-validator
```

validate.sh が順に実行するもの:

| 段階 | 内容 |
|---|---|
| actionlint | `.github/workflows/` の構文 |
| 回帰テスト | [automation/tests/](../automation/tests/) の unittest（構築スクリプト、NetworkPolicy、CI スクリプト、DB 初期化）と、アラートルールの `promtool test rules` |
| shellcheck / yamllint | `automation/` の shell、`manifests/` と `automation/infrastructure/` の YAML |
| [gitops-check.py](../automation/scripts/ci/gitops-check.py) | Application の `HEAD`、source のパス（重複を含む）、アプリと bootstrap Kustomization の登録漏れ、ExternalSecret の置き場所、`prune: false`、argocd-core の CRD の `Prune=false`、同じリソースを 2 つの Application が持っていないか、sandbox 以外の Rollout の自作 `:latest`（kyverno CLI は CRD を扱えないため） |
| [check-markdown-links.py](../automation/scripts/ci/check-markdown-links.py) | Markdown の相対リンクと見出しアンカーの切れ |
| kustomize + kubeconform | すべての `kustomization.yaml` を `--enable-helm` で描画して schema を検証。CRD のスキーマは、bootstrap の Application が指す Helm chart をその版で描画して取り出す（[chart-crd-schemas.py](../automation/scripts/ci/chart-crd-schemas.py)）。chart に無い CRD は datree のカタログを使う。schema は `~/.cache/kubeconform` にキャッシュし、取得失敗時は再試行する（CI は `actions/cache` で引き継ぐ） |
| [admission-check.sh](../automation/scripts/ci/admission-check.sh) | 描画結果に、クラスタと同じ ValidatingAdmissionPolicy を kyverno CLI で当てる（下記） |

### admission の規則

[manifests/core/admission/](../manifests/core/admission/) の ValidatingAdmissionPolicy が、クラスタの API サーバーで次を止めます。
CI は同じ定義を kyverno CLI で描画結果に当てるので、マージの前に分かります（kyverno CLI は CRD の kind を扱えないので、Application の規則は gitops-check.py が見ます）。
これは自宅のクラスタの規則です。OCI の k3s に配るもの（`manifests/oci/`、`platform/secrets/external-secrets/oci`）は対象にしません。
OCI では tailnet への公開に `loadBalancerClass: tailscale` の LoadBalancer を使います。

| policy | 止めるもの |
|---|---|
| `homelab-no-external-service`、`homelab-no-ingress` | `NodePort` / `LoadBalancer` / `externalIPs` の Service と、tailscale 以外の Ingress。許可は `nginx-gateway`（Gateway から作られる Service）と `tailscale/tailscale-split-dns` |
| `homelab-first-party-latest-*` | sandbox 以外での、自作イメージ（`harbor.internal.qroksera.com/`）の `:latest`（Deployment / StatefulSet / DaemonSet / Job / CronJob / Rollout。Rollout は CI では gitops-check.py が見る） |
| `homelab-application-prune` | Application の `prune: false`（消したくないリソースには `Prune=false` を付ける） |

Binding は `validationActions: [Deny, Audit]` で、違反する作成・変更を拒否し、監査ログにも残します（2026-12-06 から。それまで 1 週間 `[Warn, Audit]` で違反が無いことを確かめた）。
拒否は kubectl や ArgoCD の同期の応答に出ます。規則で正当なものが止まったら、規則か許可リストを直します。

自作イメージの署名の検証は ValidatingAdmissionPolicy ではありません。自宅は Talos の `ImageVerificationConfig`
（[common.yaml](../automation/infrastructure/talos/patches/common.yaml)）がノードの pull 時に検証し、`admission-check.sh` の対象外です。
OCI は Sigstore の policy-controller の `ClusterImagePolicy`（[policy-controller](../manifests/oci/infrastructure/security/policy-controller/cluster-image-policy.yaml)）で行い、
`policy.sigstore.dev/include: "true"` のラベルがある namespace の Pod だけが対象です。
CI では `publish-harbor.yml` の署名と、OCI の `policy-controller` の chart の CRD スキーマを確かめます。

```bash
# ホストから control-plane の監査ログを読む（監査ログは 100MB ごとに audit-<日時>.log へ回る）
talosctl --nodes 192.168.122.10 read /var/log/audit/kube/kube-apiserver.log \
  | grep 'validation.policy.admission.k8s.io' | tail
```

静的検証で分からないこと:

- 外部 Helm chart の Application が実際に同期できるか、admission を通るか。
- Secret の実際の値、URL の疎通、データの復元。
- operator が後から作る Service や Pod（NGINX Gateway、Tailscale）。これらは描画結果に現れません。

## ローカルの toolchain

Docker を使わずに実行する場合は、[mise.toml](../mise.toml) が CLI の版を固定しています。

```bash
sudo apt-get install -y bash ca-certificates curl git jq libpq-dev postgresql python3-venv unzip xz-utils
mise trust && mise install
mise run setup       # Python の依存を .venv に入れる
mise run validate
```

一時的な PostgreSQL を起動するテストがあるため、一般ユーザーで実行します。

個別に確認する例:

```bash
shellcheck -S error -x automation/scripts/<file>.sh
yamllint -f parsable -c .yamllint.yml manifests/<dir-or-file>
kustomize build --enable-helm manifests/<component>
python3 automation/scripts/ci/gitops-check.py
python3 -m unittest discover -s automation/tests/setup -v
promtool test rules automation/tests/observability/*.test.yaml
```

`promtool test rules` は `evaluation_interval` ごとに、いちばん長い `eval_time` までルールを評価します。
日単位の `eval_time`（例: 34d）を持つテストを `evaluation_interval: 1m` にすると 1 ファイルで数万回になり、validate が数分かかります。
長期のテストは `evaluation_interval` を 1h や 10m にし、1 分ごとの評価が要るテスト（absent の 31 分など）は別のファイルに分けます。

## GitHub Actions

| workflow | 起動 | 内容 |
|---|---|---|
| [ci-deploy-validate.yml](../.github/workflows/ci-deploy-validate.yml) | push、PR、手動 | `validate`（validate.sh）、`setup-behavior`（構築スクリプトの回帰テスト）、`platform-configs`（Loki / Alloy / Alertmanager / Renovate の設定を実際のイメージで検証。Alertmanager は通知の経路も確かめる） |
| [rebuild-drill.yml](../.github/workflows/rebuild-drill.yml) | 日曜 05:00 JST、手動、構築スクリプトを変える PR | 0 からの再構築訓練（[構築と再構築](bootstrap.md#再構築訓練)）。必須チェックではない |
| [tailscale-policy.yml](../.github/workflows/tailscale-policy.yml) | `tailscale/` の変更、手動 | Tailnet の ACL を PR で検証し、`main` で適用（[アクセス経路](access.md#tailnet)） |
| [upstream-manifests.yml](../.github/workflows/upstream-manifests.yml) | 月曜 06:00 JST、手動 | 同梱している Gateway API の CRD と system-upgrade-controller の最新リリースを取り込み、PR を作る（[更新](updates.md#同梱している-upstream-の配布物)） |
| [publish-harbor.yml](../.github/workflows/publish-harbor.yml) | アプリリポジトリから呼ぶ | イメージの build と Harbor への push（[アプリ配布](app-delivery.md)） |
| [rust-verify.yml](../.github/workflows/rust-verify.yml) | アプリリポジトリから呼ぶ | fmt、clippy、cargo-audit |

`main` は GitHub の ruleset で保護しています。変更は PR 経由で、`validate`・`platform-configs`・`setup-behavior` の成功が必須です
（承認は不要）。Image Updater の Deploy Key だけはこの制限を迂回して直接 push でき、
書き戻しの commit は `[skip ci]` 付きで検証を起動しません。
CI の job 名を変えるときは、ruleset の必須チェックも合わせて直します。そうしないと PR をマージできなくなります。

`platform-configs` を手元で実行する場合（Docker が必要）:

```bash
automation/scripts/ci/validate-platform-configs.sh
```

hitomi の Selenium sidecar は、一時的な kind クラスタで起動・終了を確かめるテストがあります（CI では実行しません）。

```bash
mise exec -- python3 automation/scripts/ci/selenium-runtime.py
```
