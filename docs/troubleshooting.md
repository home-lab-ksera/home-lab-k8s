# 障害対応

まず範囲を確かめます。

```bash
kubectl get nodes
kubectl -n argocd get applications | grep -v 'Synced.*Healthy'
kubectl get pods -A | grep -vE 'Running|Completed'
```

急いでいても、`make phase2` と `make all` は使いません。既存の VM を削除します。

## 症状から探す

| 症状 | 調べる順 |
|---|---|
| 何も届かない（Slack に healthchecks.io の通知） | ホストに SSH できるか → `virsh list --all` → [ホストを再起動したあと](operations.md#ホストを再起動したあと) |
| `kubectl` がつながらない | kubeconfig の context → VM が動いているか → `talosctl --nodes 192.168.122.10 health` → kubelet → API サーバー |
| Node が NotReady | `kubectl describe node` → `talosctl --nodes <ip> logs kubelet` → Cilium（`kubectl -n kube-system exec ds/cilium -- cilium-dbg status`） |
| 多くの Pod が ContainerCreating のまま | NFS（[下記](#ストレージ)） |
| `HostStorageUnavailable` / `HostStorageReadOnly` | [HDD が外れた](#hdd-が外れた) |
| Pod が Pending | Pod の Events → requests とノードの空き → PVC |
| ImagePullBackOff | イメージ名と digest → Harbor が動いているか → ノードの `/etc/hosts`（Talos の machine config）→ pull Secret（[下記](#harbor)） |
| CrashLoopBackOff | `--previous` のログ → 設定と Secret → 依存先（DB、api-hub） |
| Application が OutOfSync / Degraded | `kubectl -n argocd describe application` → 描画できるか → CRD があるか（[下記](#argocd)） |
| アプリの更新が終わらない（Rollout が Progressing / Degraded） | [Argo Rollouts](#argo-rollouts) |
| `VulnerabilityReport` が無い、Trivy の Job が失敗 | [Trivy Operator](#trivy-operator) |
| アプリが DB に接続できない | PostgreSQL の Pod → Pooler（[下記](#postgresql)） → Secret と証明書 |
| ExternalSecret が Ready でない | ClusterSecretStore → ESC の token → `remoteRef` のキー名 |
| URL が開けない | 名前解決 → 経路（tailnet / LAN）→ 証明書 → Gateway と Route → Service と Pod → NetworkPolicy（[下記](#url)） |
| アプリは動いているが仕事が進まない | [アプリのキュー](observability.md#アプリのキュー) |
| control-plane の応答が遅い | ホストの swap と CPU（[容量の考え方](nodes.md#容量の考え方)） |

## Node と Pod

```bash
kubectl describe node <node>
talosctl --nodes <node-ip> health
talosctl --nodes <node-ip> services
talosctl --nodes <node-ip> logs kubelet --tail 200
talosctl --nodes <node-ip> logs containerd --tail 200
kubectl -n <namespace> describe pod <pod>
kubectl -n <namespace> logs <pod> -c <container> --tail=100
kubectl -n <namespace> logs <pod> -c <container> --previous --tail=100
```

VM にはホストから `talosctl` で入ります（`192.168.122.10` が control-plane、`.12` が worker。SSH はありません）。
消えた Pod のログは、`sandbox` のものなら Loki に 7 日残っています。

## ストレージ

```bash
kubectl get pv,pvc -A
kubectl -n <namespace> describe pvc <pvc>
kubectl -n nfs-storage get pods
kubectl -n local-path-storage get pods
ssh ksera@192.168.10.11 'sudo /usr/sbin/exportfs -v; systemctl is-active nfs-kernel-server; df -h /mnt/k8s-storage'
```

- NFS の export がなくなると、RustFS、Harbor、VictoriaMetrics、home-camera が起動できません。Harbor が止まると、
  イメージを持たないノードでアプリも起動できなくなります。`/etc/exports` を直して `sudo /usr/sbin/exportfs -ra` を実行します。
### HDD が外れた

ケースが抜けた、USB が切れたなどで HDD が外れると、カーネルがファイルシステムを切り離し、NFS サーバーも止まります。
ケースを接続し直したら、ホストで次の順に戻します。

```bash
journalctl -k --since "-1h" | grep -iE "usb|sda|EXT4|I/O error"    # 何が起きたか
lsblk -d -o NAME,SIZE,MODEL,TRAN                                   # sda（H/W RAID1）が見えていること
sudo /usr/sbin/e2fsck -p /dev/sda1                                 # ジャーナルの再生と確認
sudo /usr/bin/mount /mnt/k8s-storage
findmnt /mnt/k8s-storage                                           # /dev/sda1 であること
sudo /usr/bin/systemctl start nfs-kernel-server
sudo /usr/sbin/exportfs -v                                         # /mnt/k8s-storage/nfs-share が出ること
```

- `e2fsck -p` が `UNEXPECTED INCONSISTENCY; RUN fsck MANUALLY` で止まったら、マウントしません。出力を見てから `-y` で直すかを決めます。
- マウントせずに NFS を起動しないでください。SSD 側の空のディレクトリを配ってしまい、Pod がそこへ書き込みます。
- NFS の mount は `hard`（Linux の既定）なので、NFS が戻れば VM 側は自動で再開します。RustFS と home-camera は I/O エラーで一度再起動することがありますが、自動で戻ります。
- 戻ったら、`kubectl get pods -A | grep -vE 'Running|Completed'` と、Slack の発火中アラートが消えたことを確認します。

- local-path の Pod が Pending のままなら、PV のあるノード（`k8s-worker2`）が使えるかを見ます。
- PVC を消して作り直すのは最後の手段です。local-path は実データごと消えます。

## ArgoCD

```bash
kubectl -n argocd describe application <app>
kubectl -n argocd get application <app> -o jsonpath='{.status.operationState.message}{"\n"}'
kustomize build --enable-helm manifests/<path> >/dev/null     # 手元で描画できるか
```

- 新しい CRD や PriorityClass を参照する変更は、定義した Application より先に同期されると失敗します。
  定義側の Application を Refresh して同期させれば、自動で再試行されます。
- PreSync の migration Job が失敗すると、そのアプリの同期は止まります。Job（`api-hub-migration`、`cooklog-migration`、`hitomi-migration`、`media-migration`）のログを見ます。
- 手で直したリソースは selfHeal で戻ります。直すなら Git を直します。

## URL

```bash
dig @192.168.122.101 <名前>.internal.qroksera.com +short        # 端末側の名前解決
kubectl -n nginx-gateway get gateway,svc,certificate
kubectl -n <namespace> describe httproute <route>
kubectl -n <namespace> get svc,endpointslices
kubectl -n tailscale get pods
```

- tailnet からだけ届かないなら、subnet router の Pod、経路の承認、端末側で経路を受け入れているかを見ます。
- 証明書の問題は `curl -v` で確かめます。`curl -k` で通っても、TLS が正しいことにはなりません。
- 403 は nature-remo（dashboard の `/remo/api/`）の送信元制限、404 は Route のパス制限（api-hub、s3）の可能性があります（[アクセス経路](access.md#url)）。
- Harbor への push で 413 が出るなら、ClientSettingsPolicy が Accepted かを見ます（`kubectl -n harbor get clientsettingspolicies`）。

## Harbor

```bash
kubectl -n harbor get pods
kubectl -n harbor logs deployment/harbor-core --all-containers --tail=100
talosctl --nodes 192.168.122.12 read /etc/hosts | grep harbor
talosctl --nodes 192.168.122.12 image pull harbor.internal.qroksera.com/sandbox/blog:latest
```

- core が `Waiting for PostgreSQL credentials, TLS, and verified Harbor restore` で止まっているなら、DB に接続できないか、
  DB が空です（[Harbor の起動ゲート](postgresql.md#harbor-の起動ゲート)）。印を足して通す前に、DB の中身を確かめます。
- push が `denied` や quota のエラーで失敗するなら、project `sandbox` の quota（4GiB）を見ます。
- 内部認証のエラーは [Harbor の内部認証](secrets.md#harbor-の内部認証) の Secret の組が揃っているかを見ます。

## PostgreSQL

### PgBouncer（Pooler）

sandbox のアプリは `postgresql-pooler.database.svc` に接続します。Harbor・Grafana・OCI のアプリは直接 `postgresql.database.svc` です。

```bash
kubectl -n database get pooler postgresql-pooler
kubectl -n database logs deploy/postgresql-pooler --tail=100
kubectl -n database get pods -l cnpg.io/poolerName=postgresql-pooler
kubectl -n sandbox get pods -l database.k8s-myhome.local/shared-postgresql=true
```

- `PHASE` が `active` でない、または Pod が起動しないときは CNPG の operator と Pooler のログを見ます。
- ログに `login attempt` が無いなら NetworkPolicy（`postgresql-pooler`）か、アプリの Pod にラベル `database.k8s-myhome.local/shared-postgresql: "true"` があるかを見ます。
- `certificate verify failed` は、Pooler が使う `postgresql-server-tls` の DNS 名に `postgresql-pooler.database.svc` が入っているかを見ます（[証明書](postgresql.md#証明書)）。
- 切り分けとして、同じ Secret と CA で直接 `postgresql.database.svc` に接続できるかも見られます。

```bash
kubectl -n database get cluster,pods,pvc,jobs
kubectl -n cnpg-system get pods
kubectl -n database logs postgresql-cnpg-1 -c postgres --tail=100
kubectl -n database exec postgresql-cnpg-1 -c postgres -- psql -U postgres -c 'select usename, count(*) from pg_stat_activity group by 1'
```

- `too many connections` は [接続数](postgresql.md#接続数) の割り当てを見ます。
- インスタンスが Ready にならないときは、operator のログ（`kubectl -n cnpg-system logs deploy/cloudnative-pg`）と Pod のイベントを見ます。
  operator から instance manager の 8000 に届かない場合は NetworkPolicy を確かめます。
- 証明書のエラー（`certificate has expired`）は、サーバー証明書の更新を CNPG が読み込めていない可能性があります（[証明書](postgresql.md#証明書)）。
- データが壊れた、消えた場合は [復元](postgresql.md#復元) です。

## Secret

```bash
kubectl describe clustersecretstore pulumi-esc-store
kubectl -n <namespace> describe externalsecret <name>
kubectl -n external-secrets-system logs deployment/external-secrets-operator --tail=50
```

Store が Ready でなければ、`external-secrets-system/pulumi-esc-token` の token が失効していないかを確かめます。
Secret の中身をログや端末に出す必要はありません。

## Argo Rollouts

```bash
kubectl -n sandbox get rollout
kubectl -n sandbox describe rollout <name>
kubectl -n sandbox get rs,pods -l app=<name>
kubectl -n sandbox get events --sort-by=.lastTimestamp | tail -20
```

- Rollout の `Phase` が `Progressing` のままなら、`describe` の Events と新しい Pod の状態を見ます。
  新しい Pod が Ready にならないと旧 Pod は止まりません（`maxSurge: 0` の api-hub・cooklog・nature-remo・media-worker は、先に旧 Pod が止まってから新しい Pod ができます）。
- `CreateContainerConfigError` で ConfigMap / Secret が見つからないときは、`configMapGenerator` / `secretGenerator` の hash 付きの名前に Rollout の参照が書き換わっているかを見ます（`rollout-name-reference.yaml` の `configurations` が要る）。
- `kubectl logs rollout/<name>` や `kubectl exec rollout/<name>` は使えません（CRD を kubectl が解釈しない）。Pod 名を引くか、`-l app=<name>` で選びます。
- 手で Rollout を操作しても selfHeal で戻ります。戻すときは Git を revert するか、[イメージを戻す](app-delivery.md#イメージを戻す) の手順にします。

## Trivy Operator

```bash
kubectl -n trivy-system get pods,jobs
kubectl -n trivy-system logs deploy/trivy-operator --tail=100
kubectl -n trivy-system logs trivy-server-0 --tail=100
kubectl -n sandbox get vulnerabilityreports
```

- スキャン Job が失敗したら、Job の Pod のログとイベントを見ます。失敗した Job を消すと、operator が次の同期で作り直します。
  ```bash
  kubectl -n trivy-system get jobs
  kubectl -n trivy-system describe job <job>
  kubectl -n trivy-system delete job <job>
  ```
- Harbor への通信は `trivy-system-egress` の NetworkPolicy で、共有 Gateway の VIP と DNAT 後の `nginx-gateway` Pod の 443 を許可しています。`NetworkPolicyDrops` が出るなら、その 2 つと `mirror.gcr.io` の許可を見ます。OCI は `oci-trivy-system-egress` で、tailnet 経由の自宅 Gateway の VIP（`192.168.122.100`）と `mirror.gcr.io`・Docker Hub（`*.docker.io`・`hub.docker.com`・`production.cloudfront.docker.com` など）・`check.trivy.dev` を許可しています（OCI は `scripts/oci-kube.sh` で同じコマンドを打ちます）。
- スキャンは `trivy-server-0`（local-path 2Gi、DB を保持）にクライアントが問い合わせます。サーバーが Ready でないと Job は進みません。
- レポートは 24 時間で期限切れになり、またスキャンされます。`targetNamespaces: sandbox` なので、基盤のイメージは対象外です。

## セキュリティとノードの監視

```bash
# kube-bench（直近の Job のレポート）
kubectl -n kube-system get jobs | grep kube-bench
kubectl -n kube-system logs job/<job> | grep -E '\[FAIL\]|Summary total' -A4

# Tetragon（exec / exit のイベント）
kubectl -n tetragon get pods
kubectl -n tetragon logs ds/tetragon -c export-stdout --tail=50

# node-problem-detector
kubectl -n kube-system get pods -l app=node-problem-detector
kubectl get nodes -o custom-columns='NAME:.metadata.name,READONLY:.status.conditions[?(@.type=="ReadonlyFilesystem")].status,DEADLOCK:.status.conditions[?(@.type=="KernelDeadlock")].status'

# VPA（推奨値）
kubectl -n kube-system get pods -l app.kubernetes.io/name=vertical-pod-autoscaler
kubectl -n sandbox describe vpa <name>
```

- kube-bench の FAIL は、まずどのチェックかを見て、Talos の構成上当てはまらない項目（Talos のドキュメントの expected false positives）なら `manifests/infrastructure/security/kube-bench/cronjob.yaml` の `--skip` に理由を添えて足します。
- Tetragon のイベントが出ないときは、`tetragon` の DaemonSet が全ノードで Ready か、`tetragon` のログに `Loaded sensor successfully` が出ているかを見ます（ファイル open の kprobe はこの環境でイベントが出ないため、exec / exit だけです）。`sandbox` で `curl` などが実行できないときは、`TracingPolicyNamespaced sandbox-deny-network-tools` が止めています（`kubectl -n tetragon logs ds/tetragon -c tetragon | grep deny-network-tools`）。
- node-problem-detector の Node condition が True なら、`KubernetesNodeFilesystemReadOnly` / `KubernetesNodeKernelDeadlock` が通知します。ノードのディスクとカーネルログ（`talosctl --nodes <node-ip> dmesg | tail`）を見ます。
- VPA の `Recommendation` が出ないときは、metrics-server と recommender のログを見ます。対象の Rollout が動いている必要があります。
