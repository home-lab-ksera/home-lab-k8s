# 構築と再構築

入口は [Makefile](../Makefile)、実行順は [run.sh](../automation/scripts/run.sh) が正本です。

> **`make phase2` と、それを含む `make all` は、既存の VM と Terraform の状態を削除して作り直します。**
> 通常の更新や再起動後の確認には使いません（再起動後は [日常運用](operations.md#ホストを再起動したあと)）。

## フェーズ

| コマンド | 実体 | 内容 |
|---|---|---|
| `make phase1` | [setup-host.sh](../automation/host-setup/setup-host.sh) | ホストに KVM / libvirt / Docker / Terraform / kubectl、node_exporter、unattended-upgrades、ufw、Tailscale を入れ、グループとサービスを設定 |
| `make phase2` | [clean-and-deploy.sh](../automation/infrastructure/clean-and-deploy.sh) | 名前に `k8s` を含む VM・イメージ・Terraform 状態を削除し、Talos の VM を作り、etcd の bootstrap と Cilium の導入を行う |
| `make bootstrap` | [platform-deploy.sh](../automation/platform/platform-deploy.sh) | ArgoCD の初期導入、ESC の token、root Application の適用、kubelet 証明書の確認 |
| `make phase5` | [verify.sh](../automation/scripts/verify.sh) | kubeconfig を取得し、[cluster-check.sh](../automation/scripts/cluster-check.sh) で Node・Pod・ArgoCD の状態を確認 |

`make all` は上から順に実行し、失敗したところで止まります。出力は `automation/run.log` に追記されます。
`phase1` は sudo を使いますが、root では起動できません。一般ユーザーで実行します。

## リポジトリの外で用意するもの

| 用意するもの | 使われ方 |
|---|---|
| Pulumi ESC の環境 `ksera/k8s/secret` と、その access token | すべての Secret の元。token は bootstrap が Secret にする（[Secret 管理](secrets.md)） |
| Cloudflare の API token | wildcard 証明書の DNS-01 |
| Tailscale の OAuth クライアント | Operator と subnet router。tailnet 側で Split DNS を `192.168.122.101` に向ける |
| GitHub の OAuth App | ArgoCD のログイン。callback は `https://argocd.internal.qroksera.com/api/dex/callback` |
| GitHub の Deploy Key（書き込み可） | Image Updater がこのリポジトリへ digest を書き戻す |
| GitHub の webhook（このリポジトリ、`push`） | ArgoCD をすぐ同期させる。secret は `argocd-secret` の `webhook.github.secret`（[GitOps](gitops.md#webhook)） |
| GitHub App（Org、Self-hosted runners の読み書き） | OCI の arm64 の runner の登録。秘密鍵は ESC（[アプリ配布](app-delivery.md#arm64-のビルド)） |
| Cloudflare の Authenticated Origin Pulls のクライアント証明書 | 公開の入口の mTLS（[アクセス経路](access.md#cloudflare-以外からの接続を断るauthenticated-origin-pulls)） |
| NFS の共有 | ホストの `/mnt/k8s-storage/nfs-share`。標準のフェーズは作らない（[setup-storage.sh](../automation/host-setup/setup-storage.sh) はディスクを操作するため、対象を確認して手で実行する。export も `192.168.122.0/24` に絞ってこのスクリプトが設定する） |

ESC に入れるキーは [Secret 管理](secrets.md#一覧) を参照してください。

## 設定ファイル

```bash
cp automation/settings.toml.example automation/settings.toml
```

`settings.toml`（Git 管理外）が効くのは、control-plane の IP、Pulumi の token、Harbor の pull 用認証情報などスクリプトの動作だけです。
`[harbor]` の `pull_username` / `pull_password`（ESC の `harbor-pull-username` / `harbor-pull-password` と同じ）は、Talos がイメージ署名を検証するときに Harbor へ接続するため phase2 の machine config に入ります。
クラスタの構成はこのファイルからは生成されません。次の値はそれぞれのファイルに固定されています。

- VM の名前・IP・サイズ: [variables.tf](../automation/infrastructure/variables.tf)。既定を変えるときだけ `terraform.tfvars` を書きます（[例](../automation/infrastructure/terraform.tfvars.example)）。
- Git の URL、ドメイン、NFS の場所、ESC の環境名: 各マニフェスト。

Talos と Kubernetes の版は [talos-upgrade.yaml](../manifests/platform/tuppr/talos-upgrade.yaml) と [kubernetes-upgrade.yaml](../manifests/platform/tuppr/kubernetes-upgrade.yaml)（Tuppr の CR。稼働中の版）から読みます。
`clean-and-deploy.sh` は `talosctl`（setup-host が入れる。なければ `.talos/bin` に取得）で machine config を生成し、`~/.talos/config` と `~/.kube/config` を更新します。

## 手順

```bash
make phase1
# いったんログアウトして入り直す（libvirt / docker グループを反映）
make phase2
make bootstrap
make phase5
```

### bootstrap がすること

1. ホストの kubeconfig（`~/.kube/config`）で `kubectl get nodes` を確認する。
2. [upstream の定義](../manifests/platform/argocd-config/upstream/kustomization.yaml) と同じ版の ArgoCD を入れ、server の起動を待つ。
3. `external-secrets-system/pulumi-esc-token`（キー `accessToken`）を作る。token は環境変数 `PULUMI_ACCESS_TOKEN` か `settings.toml` から読む。
4. [bootstrap-root](../manifests/bootstrap/app-of-apps.yaml) を適用する。
5. ArgoCD が入れる kubelet-csr-approver（wave 3）が [kubelet の serving 証明書](nodes.md#kubelet-の-serving-証明書) の CSR を承認するのを待ち、全ノードの TLS を検証する（20 分まで）。失敗したら bootstrap は失敗で終わる。

ここから先は ArgoCD が [sync wave の順](gitops.md#application-一覧) に全 Application を入れます。
bootstrap の終了は、全体の収束を意味しません。Gateway の準備ができるまで ArgoCD の画面を見るには port-forward を使います。

```bash
ssh -L 127.0.0.1:8080:127.0.0.1:8080 ksera@192.168.10.11 \
  'kubectl -n argocd port-forward --address=127.0.0.1 svc/argocd-server 8080:80'
```

### phase5 の副作用

`make phase5` は Talos から kubeconfig を取得し直し（`talosctl kubeconfig`）、手元の kubeconfig をバックアップしてから上書きします
（`KUBECONFIG` を指定していればその最初のパス、なければ `~/.kube/config`）。
`CI=true` または `VERIFY_SKIP_SSH=true` では何もせず成功で終わります。

## 作り直すときの順序

作り直すと、VM のディスクにあるもの（PostgreSQL、Alloy のデータ、Trivy サーバーの DB）は消えます。NFS 上のデータは残ります。

**作り直す前に**

1. PostgreSQL の手動バックアップを実行し、成功を確認する（[バックアップ](postgresql.md#バックアップ)）。バックアップは RustFS のバケットに残ります。
2. Talos の machine config と暗号鍵は作り直される（`automation/infrastructure/.talos/`）ため、古い etcd snapshot を使う予定があるなら古い machine config を退避する（[暗号化](nodes.md#secret-の暗号化と監査ログ)）。

**作り直したあと**

1. ESO が Ready になり、ExternalSecret が Secret を作るのを待つ。
2. 空の PostgreSQL が起動したら、dump を復元する（[復元](postgresql.md#復元)）。
   Harbor は DB に復元済みの印があるまで起動しません。印は dump に含まれています。
3. NFS の PV は新しい名前で作られます。Harbor のイメージ、RustFS のオブジェクト、録画の spool は、
   古いディレクトリ（`<namespace>-<pvc>-pvc-<uid>`）から新しいディレクトリへ移します（[ストレージ](storage.md#nfs-のディレクトリ)）。
4. Harbor の設定（project、Robot Account、保持ルール、GC）は DB の `registry` にあるので、2 の復元で戻る。DB を戻さない場合は設定し直す（[Harbor](storage.md#harbor)）。
   Harbor が空の間はアプリのイメージを pull できないため、各アプリの CI を再実行してイメージを公開します。
5. アプリの動作は [日常運用](operations.md#日々の確認) の項目で確認する。

Harbor のデータを引き継がない場合、アプリは「CI の再実行 → Image Updater の書き戻し → 同期」で戻ります。

## 再構築訓練

[rebuild-drill.yml](../.github/workflows/rebuild-drill.yml) が毎週日曜 05:00 JST に、GitHub-hosted runner（ネスト KVM）の上で
この手順を 0 から通しで実行します（[スクリプト](../automation/scripts/ci/rebuild-drill.sh)）。
手動実行と、構築スクリプトを変える PR でも動きます。所要時間は 25 分ほどです（phase1 が 3 分、phase2 が 7 分、収束が 12 分）。

| 段階 | 実行するもの |
|---|---|
| phase1 | `run.sh phase1`（本物の `setup-host.sh`） |
| phase2 | `run.sh phase2`（本物の `clean-and-deploy.sh`、Terraform、`talos-bootstrap.sh`）。続けて 2 ノードの Ready、NFS のマウント、Secret の暗号化と監査ログを確かめる |
| bootstrap | `run.sh bootstrap`（本物の `platform-deploy.sh`）。ArgoCD は `main` を同期する |
| 収束 | main（PR では base ブランチ）にある全 Application が作られ、Secret に依存しないものが Synced / Healthy になるまで最大 45 分待つ |

本番との違い:

- 本番の Secret は渡しません。ESO の token はダミーなので、ExternalSecret・Harbor・アプリ・Tailscale・証明書は収束しません。
  DB の migration を PreSync に持つアプリ（api-hub、cooklog、hitomi、hitomi-pdf、portfolio）は `OutOfSync / Missing` のままになります。
  そのため Tailscale、Cloudflare、Slack、Git への書き戻しには何も届きません。
- VM のメモリを 4GiB + 7GiB に縮めます（runner が 16GiB のため）。台数・IP・vCPU は本番と同じです。
- NFS の共有は runner に作ります。本番では `setup-storage.sh` で手作業で作るものです。

失敗したら、job の summary と artifact `rebuild-drill-diagnostics`（Application・Pod・event の一覧）を見ます。
鍵、token、Terraform の state は保存しません。リポジトリが public なため、ログと artifact は誰でも読めます。
