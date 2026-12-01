# Python スクリプトを既製の仕組みに置き換える

自作の Python を減らし、Renovate・ArgoCD・kubeadm・Kubernetes の admission・Alertmanager など、既製の仕組みに任せる。
1 フェーズが 1 PR。CI が通ればマージし、反映を確かめてから次のフェーズへ進む。終わったらこのファイルを消す。

## 今あるもの（テストを除く 19 本）と行き先

| Python | 行き先 | フェーズ |
|---|---|---|
| `ci/dispatch-renovate-validation.py` | Mend Renovate の GitHub App で動かすと PR が普通に CI を起動するので不要 | 1 |
| `ci/vendor-renovate-charts.py`、`ci/vendor-helm-charts.py` | Harbor と RustFS の chart の同梱をやめ、ArgoCD の `--enable-helm` で取得する（設定済み） | 1 |
| `diagnostics/camera-secret-bootstrap.py`、`diagnostics/s3-download-benchmark.py` | どこからも使われていない。削除 | 2 |
| `approve-kubelet-serving.py`、`verify-kubelet-serving.py` | 構築時の承認も kubelet-csr-approver に任せる。確認は kubectl で済ませる | 2 |
| `manifests/platform/harbor/scripts/harbor-config.py` | Harbor の設定は共通 PostgreSQL の `registry` にあり、毎日の dump と毎週の復元訓練で守られている。削除 | 3 |
| `manifests/platform/observability/scripts/weekly-report.py` | 判定は vmalert のアラート、一覧は Grafana、まとめは Alertmanager の 1 日 1 回の warning 通知 | 4 |
| `ci/policy-check.py` | 移行期の規則は削除。残りは ValidatingAdmissionPolicy（クラスタで拒否）と、CI の kyverno CLI（同じ定義を描画結果に当てる） | 5 |
| `ci/consistency-check.py` | 移行期の検査は削除。`targetRevision: HEAD` の検査は 5 の policy に入れる | 5 |
| `infrastructure/apiserver-security/configure.py` | kubeadm の ClusterConfiguration に `extraArgs` / `extraVolumes` を直接書き、鍵と監査ポリシーは shell で置く | 6 |

### 残すもの（置き換える仕組みが無い）

| Python | 理由 |
|---|---|
| `manifests/platform/rustfs/scripts/scanner-monitor.py` | RustFS が scanner の状態をメトリクスで出さない |
| `ci/gitops-check.py` | 「`manifests/apps/<app>/` があるのに Application が無い」という登録漏れは、policy では表せない。5 で R-007 の重複検出を引き取る |
| `ci/selenium-runtime.py` | kind で Selenium sidecar の起動順を試す結合テスト。既製の代わりが無い |
| `ci/validate-platform-configs.py` | 40 行で、Loki・Alloy・Renovate の validator をコンテナで動かすだけ。4 で Renovate の分が無くなったら shell にする（任意） |

## フェーズ 1: Renovate を GitHub App に移し、chart の同梱をやめる

**ユーザーの操作（先に要る）**: GitHub の Settings → Applications → Renovate → Repository access に `home-lab-k8s` を足す。
（`gh api` で足せるか先に試す。org owner の token なら `PUT /user/installations/181245298/repositories/<id>` で足せる）

1. `renovate.json` はそのまま使う（App の preset と同じ書式）。`minimumReleaseAge`、自動マージ、Kubernetes の regex、ArgoCD の regex は App でも効く
2. `.github/workflows/renovate.yml`、`.github/renovate-runner.json`、`dispatch-renovate-validation.py`、`vendor-*.py` とテストを消す
3. `manifests/platform/harbor/charts/`、`manifests/platform/rustfs/charts/` を消す。`validate.sh` の `vendor-helm-charts.py --check` を外す
   （CI の `kustomize build --enable-helm` は chart を取りに行けるので、そのまま通る）
4. `.gitignore` に `manifests/**/charts/` を足す（手元の `kustomize build` が作る取得物を commit しない）
5. `validate-platform-configs.py` から `renovate-runner.json` の検証を外す
6. docs: updates（Renovate の節、Harbor / RustFS の手順）、validation、operations

**確認**: App が Dependency Dashboard を作り直す。次の patch の PR で、CI が自動で走り、auto-merge が効くこと。
Harbor と RustFS の Application が、chart の取得を伴う同期で Synced / Healthy のまま（ハッシュの差で再起動しないこと）。

**リスク**: 同期のたびに `helm.goharbor.io` と `charts.rustfs.com` に取りに行く。止まっていれば同期が失敗し `ArgoCDApplicationOutOfSync` が鳴るが、動いている Pod には影響しない（cert-manager などと同じ扱い）。

## フェーズ 2: 使っていないものと、構築時の CSR 承認

1. `diagnostics/camera-secret-bootstrap.py`、`diagnostics/s3-download-benchmark.py` を消す
2. `kubelet-serving-certificates.sh` を、Python を使わない形にする
   - `--prepare`: 承認はしない。kubelet-csr-approver が承認するのを待つ（`kubectl get csr` で Approved を待つ）
   - 検証: `kubectl get --raw /api/v1/nodes/<node>/proxy/healthz` が TLS 検証つきで通ることを、kubectl だけで確かめる
   - bootstrap の順序: approver（wave 3）が動く前に metrics-server が証明書を待つ。今の wave で足りるかを再構築訓練で確かめる
3. `approve-kubelet-serving.py`、`verify-kubelet-serving.py`、`kubelet-serving-nodes.json` とテストを消す
4. docs: nodes、bootstrap

**確認**: 構築スクリプトを変える PR なので、再構築訓練（`rebuild-drill.yml`）が PR で動く。訓練の ArgoCD は `main` を同期し、approver は main にあるので、初回の CSR を approver が承認して metrics-server が Ready になるところまで確かめられる。

## フェーズ 3: harbor-config.py を消す

1. CronJob `harbor-config`、ConfigMap、`harbor-config.json`、ExternalSecret `harbor-robot-secret.yaml`、テストを消す
2. docs/storage.md の Harbor の節を、「設定は DB の `registry` にあり、DB の復元で戻る」に書き直す。作り直しで DB を戻さない場合の手順（UI で設定する値の表）は残す
3. docs: bootstrap、architecture、operations、secrets

**確認**: harbor Application と config-secrets が Synced / Healthy。CronJob と Secret が消えている。

## フェーズ 4: 週次レポートをアラートと 1 日 1 回の通知にする

1. vmalert にアラートを足す（すべて warning、promtool のテストつき）
   - `ContainerMemoryNearLimit`: working set / memory limit が 90% を 30 分超える
   - `ContainerOOMKilled`: 直近 1 時間に OOMKilled で再起動した
   - `NodeRequestsHigh`: Node の memory / CPU requests が allocatable の 85% を超える
   - ディスクの満杯予測（`HostDiskFillingUp` など）とホストの資源（`HostMemoryLow`、`HostSwapThrashing`）はすでにある
2. Alertmanager: warning を `slack`（または別の receiver）へ、`time_intervals`（毎日 09:00〜09:30 JST）の間だけ、
   `group_by: [severity]`・`repeat_interval: 24h` で送る。critical は今どおり即時
3. Grafana: 週次レポートの中身（7 日のアラート一覧、再起動の上位、PVC と容量の見通し、limit の使用率）をダッシュボード 1 枚にする
4. CronJob `weekly-observability-report`、スクリプト、NetworkPolicy `allow-weekly-report-egress`、テストを消す
5. docs: observability（通知と週次レポート）、operations（定期処理）、nodes（容量の考え方）

**確認**: 発火中の warning（今は Grafana のメモリなど）が翌朝 09:00 に 1 通で届く。届いたら、件数が多すぎないかをユーザーと見る。

**注意**: 月曜にまとめて 1 通、という形は無くなる。問題がある日だけ届く。

## フェーズ 5: policy を ValidatingAdmissionPolicy に移す

1. `policy-check.py` の移行期の規則（R-001、R-003、R-008、R-011、R-012）と、`consistency-check.py` の ExternalSecret 分割の検査を消す
2. 残りを ValidatingAdmissionPolicy（CEL）にする。置き場所は `manifests/core/admission/`
   - R-004: sandbox 以外で自作イメージの `:latest`
   - R-010: `NodePort` / `LoadBalancer` / `externalIPs` の Service と Ingress。許可するのは Split DNS と、operator が作るもの（NGINX Gateway、Tailscale）
   - R-006: Application の `prune: false`（許可リストつき）と、bootstrap の外の `targetRevision: HEAD`
   - R-005: ExternalSecret の置き場所はファイルの場所の規則なので、policy では表せない。`gitops-check.py` に移す
3. 最初は `validationActions: [Warn, Audit]` で入れ、1 週間ほど audit を見て、誤検知が無ければ `[Deny]` にする
4. CI: 同じ policy を kyverno CLI（`kyverno apply <policy> --resource <描画結果>`）で全 kustomization の描画結果に当てる。toolchain の Dockerfile と mise.toml に kyverno を足す
5. R-007（Application の名前と source の重複）と R-009（同じリソースを 2 つの Application が持つ）は `gitops-check.py` に寄せる
6. `policy-check.py`、`policy-check.sh`、`consistency-check.py`、`consistency-check.sh` を消す
7. docs: validation、network-policy（Service の公開）

**確認**: Warn の期間中、ArgoCD の同期で警告が出ないこと（`kubectl get events -A | grep -i admission`、API の監査ログ）。

**リスク**: 誤った policy を Deny にすると、ArgoCD の同期や operator が Service を作るのを止める。必ず Warn から始め、Deny への切り替えは別 PR にする。

## フェーズ 6: apiserver の設定を kubeadm の設定に書く

1. `main.tf` の kubeadm 設定（heredoc）に、`apiServer.extraArgs`（暗号化・監査の 6 つ）と `extraVolumes`（2 つ）を直接書く
2. 鍵と監査ポリシーの準備を shell にする
   - `audit-policy.yaml` は `automation/infrastructure/apiserver-security/` に静的なファイルとして置き、`file` provisioner で送る
   - 暗号化の鍵は「無ければ作る」だけ（`head -c 32 /dev/urandom | base64`、umask 077）。既存の鍵は触らない
3. 稼働中のクラスタは変えない（`configure.py manifest` で直すモードは、今のクラスタにすでに当たっている）
4. `configure.py` とテスト（`test_apiserver_security.py`）を消し、静的なファイルの形を検査する軽いテストに置き換える（任意）
5. docs: nodes（Secret の暗号化と監査ログ）

**確認**: PR で再構築訓練が通る。訓練のスクリプトに、作り直した control-plane で次を確かめる段を足す。
`/var/log/kubernetes/audit/audit.log` が書かれている。Secret が etcd で暗号化されている（`etcdctl get` の値が `k8s:enc:aescbc` で始まる）。

## 順番と所要

1 → 2 → 3 → 4 → 5（Warn）→ 6 → 5（Deny）。1 だけはユーザーの操作が先に要る。
2 と 6 は再構築訓練（25 分ほど、GitHub の runner、構築スクリプトを変える PR で自動で動く）で確かめる。5 の Deny への切り替えは、Warn を入れて 1 週間後。
