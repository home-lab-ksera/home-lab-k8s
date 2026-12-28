# アプリ配布

アプリのリポジトリに push してから、クラスタの Pod が入れ替わるまでの流れです。

```mermaid
flowchart LR
  Push[アプリの既定ブランチへ push] --> CI[GitHub Actions: build / smoke / scan]
  CI -->|Tailscale| Harbor[Harbor: sandbox/<image>:latest]
  Harbor --> IU[Image Updater: digest を検知]
  IU -->|commit| Git[このリポジトリの kustomization.yaml]
  Git --> Argo[ArgoCD が同期] --> Rollout[Argo Rollouts: 新しい Pod が Ready になってから入れ替え] --> Pod[Pod]
```

push からの所要時間は、CI の時間に加えて、Image Updater の確認間隔（2 分）と ArgoCD の確認間隔（5 分）の分だけかかります。

## CI: build と公開

各アプリのリポジトリは、自分のテストの job と、共通 workflow の呼び出しだけを持ちます。

```yaml
  publish:
    needs: test
    uses: home-lab-ksera/home-lab-k8s/.github/workflows/publish-harbor.yml@main
    permissions:
      contents: read
      id-token: write
    secrets: inherit
    with:
      image_name: my-app        # Harbor の sandbox/<image_name>
      # dockerfile: apps/x/Dockerfile   context: .   test_target: test   build_args: KEY=VALUE
      # smoke_command: bash scripts/smoke.sh my-app:ci
      # platforms: linux/amd64,linux/arm64   # OCI の A1（arm64）でも動かすときだけ
      # arm64_on_oci: true                    # private で、QEMU では遅すぎるときだけ（下の「arm64 のビルド」）
```

[publish-harbor.yml](../.github/workflows/publish-harbor.yml) がすること:

1. buildx で build する（GitHub Actions のキャッシュを使用）。
2. smoke テストと Trivy のスキャンを実行する。HIGH/CRITICAL の修正可能な脆弱性が見つかると失敗し、公開を止めます。CycloneDX の SBOM も作ります。
3. 既定ブランチへの push のときだけ、Tailscale に OIDC で接続して Harbor に push する。PR と手動実行は 2 まで。
4. `build-<run-id>-<attempt>-<sha>` タグで push し、その commit が既定ブランチの先頭と一致するときだけ `latest` を付け替える。
5. push したイメージの digest が、build したものと一致することを確かめる。
6. 公開した digest に cosign で keyless 署名し、SBOM を attestation として付けます（下の「イメージの署名と検証」）。

`platforms` に `linux/arm64` を含めると、別の job（`build-arm64`）が arm64 を build して `<タグ>-arm64` に push し、digest を確かめます。
publish の job は `build-arm64` を待たずに並行して動き、amd64 を `<タグ>-amd64` に push して確かめます。両方が終わると `finalize` の job が 2 つを 1 つの manifest list（`<タグ>`）にまとめ、署名・SBOM の添付・`latest` の付け替えをします。smoke と Trivy は amd64 だけです。

### イメージの署名と検証

`publish-harbor.yml` は、Harbor に push した digest（`<image>@sha256:...`）に cosign で **keyless 署名**し、CycloneDX の SBOM を attestation として付けます。
秘密鍵は使いません。GitHub Actions の OIDC で短命の証明書を取り、次の identity で検証できます。

- issuer: `https://token.actions.githubusercontent.com`
- subject: `https://github.com/home-lab-ksera/home-lab-k8s/.github/workflows/publish-harbor.yml@refs/heads/main`

署名と attestation は Harbor（非公開）に保存されます。

自宅の `sandbox` の自作イメージは、Talos の `ImageVerificationConfig`（[common.yaml](../automation/infrastructure/talos/patches/common.yaml)）がノードの containerd の pull 時に検証します。
`harbor.internal.qroksera.com/sandbox/*` に一致するイメージだけを対象にし、GitHub Actions の OIDC の keyless 署名（issuer と subject は下記）を要求します。
一致しないイメージ（公開イメージや Talos 自身のイメージ）は検証せず許可します。検証に失敗した pull は拒否されます。
署名の取得には machine config の `RegistryAuthConfig`（`automation/settings.toml` の `[harbor]` の pull 用 robot。ESC の `harbor-pull-username` / `harbor-pull-password` と同じ）を使います。

OCI の `sandbox` は k3s なので、引き続き Sigstore の [policy-controller](../manifests/oci/infrastructure/security/policy-controller/)（Application `oci-policy-controller` / `oci-policy-controller-config`）の `ClusterImagePolicy homelab-harbor-sandbox` で検証します。
検証の対象はラベル `policy.sigstore.dev/include: "true"` を付けた namespace の Pod です（今は `sandbox` だけ）。
OCI は `spec.mode: warn` のままにしています（署名のない自作イメージを許可しつつ警告だけにする）。
署名は自宅の Harbor から取得するため、`enforce` にすると自宅が止まっている間に OCI で新しい Pod を作れなくなります（2026-12-28 に自宅の作り直し中に Harbor の名前解決が失敗し、検証できないことを確認）。
自宅の可用性に依存せずに検証できるようになるまで `warn` のままにします。
`no-match-policy: warn` は、ポリシーの対象にならないイメージ（OCI の `rsshub-redis` など）を許可するためのものです。

```bash
# 署名の確認
cosign verify \
  --certificate-identity https://github.com/home-lab-ksera/home-lab-k8s/.github/workflows/publish-harbor.yml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  harbor.internal.qroksera.com/sandbox/api-hub@sha256:<digest>
```

SBOM は attestation から取り出せます（`cosign download attestation ...`）。ビルド時の Trivy は HIGH/CRITICAL の修正可能な脆弱性で公開を止めます。
公開済みのイメージは、自宅と OCI のクラスタ内の Trivy Operator が 24 時間ごとに再スキャンし、`VulnerabilityReport` に残します（[監視](observability.md#セキュリティの監視)）。

### arm64 のビルド

| リポジトリ | runner | 備考 |
|---|---|---|
| public | GitHub の `ubuntu-24.04-arm`（無料） | ネイティブ |
| private | `ubuntu-latest` + QEMU | 既定。Dockerfile の build 段を `FROM --platform=$BUILDPLATFORM` にして、Rust は `TARGETARCH` に合わせてクロスコンパイルすれば速い |
| private で `arm64_on_oci: true` | OCI の self-hosted runner `oci-arm64` | ネイティブ。QEMU では遅すぎる Dockerfile（RSSHub-private など、build 段も arm64 で動かすもの）向け |

`oci-arm64` は OCI の k3s の actions-runner-controller（Application `oci-arc-controller`・`oci-arc-runners`）が、job が来たときだけ作る runner です。

- **同時に動くのは 1 つだけです（`maxRunners: 1`）。** ほかの job は GitHub 側で待ち行列になり、前の job が終わると順に動きます。
  待ちの時間は job の `timeout-minutes`（120 分）に含まれません。GitHub は 24 時間待っても runner が付かない job を取り消します。
- runner に docker daemon はありません。build は同じクラスタの rootless の buildkitd（Application `oci-buildkit`、namespace `buildkit`）に
  `docker buildx` の remote driver で頼み、buildkitd が Harbor に直接 push します（ノードの tailnet から届くので、Tailscale の一時端末は作りません）。
  キャッシュは buildkitd の PVC に残り、10GB を超えると古いものから消えます。
- ノードは 1 OCPU なので、buildkitd の CPU は 0.75 コアまで、メモリは 3.5GiB までです。ほかのアプリと同じノードで動くので、重い build の間は少し遅くなります。
- runner の登録は GitHub App（Organization の Self-hosted runners の読み書きだけ）で行います。App ID（6096850）と installation ID（190004002）は [arc-github-app.yaml](../manifests/platform/secrets/external-secrets/oci/arc-github-app.yaml) に書き、秘密鍵だけを ESC の `arc-github-app-private-key` に置きます。
- Organization の Default の runner group は public のリポジトリに使わせない設定（既定）のままにします。self-hosted runner は fork からの PR でコードを実行されうるためです。

Rust のリポジトリは [rust-verify.yml](../.github/workflows/rust-verify.yml) も呼びます。fmt、clippy、cargo-audit のどれかに指摘があると失敗し、
publish はその成功を待ちます。ビルドに含まれない crate への指摘は、理由を添えて各リポジトリの `.cargo/audit.toml` で除外します。

共通 workflow は `@main` で参照されるため、変更は全アプリの次の publish に効きます。変えたら、まず 1 つのリポジトリで公開まで確認します。

### CI の認証情報

| Secret | 内容 |
|---|---|
| `TS_OAUTH_CLIENT_ID`、`TS_AUDIENCE` | Tailscale の trust credential（GitHub の OIDC を信頼し、`tag:ci-harbor` の一時端末を作る） |
| `HARBOR_USERNAME`、`HARBOR_PASSWORD` | Harbor の Robot Account（`sandbox` の push / pull） |

public のリポジトリは Organization の Secret を使います。private のリポジトリには同じ 4 つを repository の Secret として登録します。

Tailscale の trust credential は、対象の Organization とリポジトリ、`push` イベント、ブランチ（`refs/heads/ma*`）を条件にしています。
このパターンは `main` と `master` のほか、`ma` で始まる他のブランチにも一致します。
CI の一時端末が届くのは Harbor（共有 Gateway の 443）だけです（[Tailnet](access.md#tailnet)）。

## Image Updater: digest の書き戻し

[sandbox-images.yaml](../manifests/platform/ci-cd/image-updater/sandbox-images.yaml) に登録した 10 のイメージについて、
`latest` の digest が変わると、このリポジトリの `manifests/apps/<app>/kustomization.yaml` の `images` を書き換えて `main` に commit します。

- commit は Deploy Key で直接 push され、`[skip ci]` が付きます。
- マニフェストのイメージ名は `harbor.internal.qroksera.com/sandbox/<image>:latest` のままで、Kustomize が digest を付けます。
  実際に動くイメージは `kustomize build manifests/apps/<app>` の出力で確認します。
- digest が Git に残るため、いつ何を配ったかは履歴で分かります。

入れ替わり方は workload の種類で違います。

| 種類 | 入れ替わり |
|---|---|
| Rollout | 新しい Pod が Ready になってから旧 Pod を止める。単一プロセスを保つもの（api-hub、cooklog、nature-remo、media-worker）は旧 Pod を止めてから新しい Pod を作る（短い停止） |
| StatefulSet（home-camera） | 古い Pod が止まってから新しい Pod。録画中なら書きかけのファイルが残ることがある |
| CronJob | 次に作られる Job から。実行中の Job は古いイメージのまま |

同じ Application の中の workload は一緒に更新されます。別の Application との同時切り替えは保証されません。
API を変えるときは、古い呼び出し側でも動く形で先に配ります。

### 段階リリース（Argo Rollouts）

アプリの Deployment は Argo Rollouts の `Rollout`（`argoproj.io/v1alpha1`）に移行しています（home と OCI の両方）。
`maxSurge: 1` のアプリは `steps: [{setWeight: 100}, {pause: {duration: 60s}}]` で、新しい Pod が Ready になってから旧 Pod を 60 秒残し、異常があれば戻せるようにします。
単一プロセスを保つアプリは `maxSurge: 0`・`maxUnavailable: 1`・`steps: [{setWeight: 100}]` で、旧 Pod を止めてから新しい Pod を作ります。
Argo Rollouts の dashboard は置いていません。

段階的に出したいときは、`manifests/apps/<app>/manifest.yaml` の `strategy.canary.steps` に `setWeight`・`pause`・`analysis` を足します。
時間を指定しない `pause` で止める場合は、Argo Rollouts の CLI（`kubectl argo rollouts`）か ArgoCD の操作で再開します（CLI はクラスタに常駐させていません）。
Argo Rollouts の health は ArgoCD が判定し、異常があれば `ArgoCDApplicationUnhealthy` が通知します。
状態は `kubectl -n sandbox get rollout` と `kubectl -n sandbox describe rollout <name>` で見ます（OCI は `scripts/oci-kube.sh`）。

## イメージを戻す

`kustomization.yaml` の digest を revert しても、Image Updater が `latest` の digest に書き戻します。戻すには `latest` 自体を変えます。

1. **通常**: アプリのリポジトリで原因の commit を revert して push する。CI が新しい `latest` を公開します。
2. **急ぐとき**: Harbor の UI で、`latest` タグを今の artifact から外し、戻したい artifact に付ける。
   戻せるのは Harbor に残っている直近 5 件までです（[Harbor](storage.md#harbor)）。

## アプリを追加する

1. **マニフェスト**: `manifests/apps/<app>/` に `manifest.yaml`、`kustomization.yaml`（`images` に `newTag: latest` のエントリ）、
   URL が要るなら `access.yaml` を作る。既存のアプリを写すのが早いです。
   - Deployment ではなく Argo Rollouts の `Rollout`（`argoproj.io/v1alpha1`）で作ります。`strategy.canary.steps` は、単一プロセスを保つアプリは `[{setWeight: 100}]`（`maxSurge: 0`・`maxUnavailable: 1`）、それ以外は `[{setWeight: 100}, {pause: {duration: 60s}}]`（`maxSurge: 1`・`maxUnavailable: 0`）にします。
   - `configMapGenerator` / `secretGenerator` で ConfigMap / Secret を作り、Rollout から参照する場合は、
     `configurations: [rollout-name-reference.yaml]` を `kustomization.yaml` に足し、
     [hitomi-pdf の rollout-name-reference.yaml](../manifests/apps/hitomi-pdf/rollout-name-reference.yaml) を写します
     （Kustomize は custom resource の参照を自動では書き換えないため）。
   - ConfigMap / Secret の変更で Pod を作り直したい場合は、Rollout の metadata に `reloader.stakater.com/auto: "true"` を付け、
     Application の `ignoreDifferences` に `argoproj.io/Rollout` の `reloader.stakater.com/last-reloaded-from` を足します（[cooklog-app.yaml](../manifests/bootstrap/applications/user-apps/cooklog-app.yaml) の例）。
   - イメージは digest 固定になるので、`imagePullPolicy: IfNotPresent` を明示します（`:latest` は既定が Always のため）。
   - `resources` の requests と memory の limit を書きます。
   - リソースの推奨値を VPA で見るなら、`manifests/platform/vpa/vpa.yaml` に `targetRef` が `kind: Rollout` の VPA を足します。
2. **Application**: `manifests/bootstrap/applications/user-apps/<app>-app.yaml` を作り（Project `apps`、wave 12、`targetRevision: HEAD`）、
   同じディレクトリの `kustomization.yaml` に足す。Reloader を使うなら上の `ignoreDifferences` と `RespectIgnoreDifferences=true` を入れる。
3. **通信**: `sandbox` は default-deny です。必要な [NetworkPolicy](network-policy.md#許可を足す) を足す。
4. **Secret / DB**: 必要なら [ExternalSecret](secrets.md)、[DB](postgresql.md#アプリから使う) を用意する。
5. **URL**: [URL を足す](access.md#url-を足す) の手順で Route と DNS を足す。
6. **自動更新**: `sandbox-images.yaml` に Application 名とイメージを登録する。登録しないと digest は更新されません。
7. **CI**: アプリのリポジトリに呼び出し側の workflow を置く（下記）。
8. [GitOps の一覧](gitops.md#application-一覧) と [アプリ一覧](apps.md) を直す。

最初のイメージが Harbor にない状態で 1〜2 をマージすると、Pod は ImagePullBackOff になります。先に CI でイメージを公開しておきます。

### 呼び出し側の workflow を作る

```bash
make add-runner REPO=my-app            # 所有者は既定で home-lab-ksera
make add-runner REPO=owner/my-app
```

`gh` で認証済みである必要があります。スクリプトは GitHub の API でリポジトリの公開範囲と既定ブランチを調べ、次を行います。

- `automation/scripts/github-actions/.github/workflows/build-and-push-<repo>.yml` に workflow を生成する（Git 管理外）。
  中身を確認し、テストの job を足して、アプリのリポジトリの `.github/workflows/` に commit します。
- private のリポジトリなら、上の 4 つの Secret を登録する。値は環境変数から読み、なければ端末で非表示入力します。
  値をコマンドの引数に書きません。

```bash
make add-runner REPO=my-app RUNNER_ARGS=--force             # 生成済みのファイルを上書き
make add-runner REPO=my-app RUNNER_ARGS=--non-interactive   # 4 つの値が環境変数にあるとき
```

イメージ名はリポジトリ名を小文字にしたもので、ルートの Dockerfile を build する前提です。違う場合は生成後に `with:` を直します。

## 確認

```bash
kubectl -n argocd logs deployment/argocd-image-updater-controller --tail=50
kubectl -n sandbox get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.containerStatuses[*].imageID}{"\n"}{end}'
kubectl -n sandbox get rollout
kubectl -n sandbox describe rollout <app>
git log --oneline --grep='automatic update' | head
```
