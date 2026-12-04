# OCI の Always Free に 2 つ目のクラスタを置く

自宅のクラスタはそのままに、OCI（ap-tokyo-1）の A1 に別のクラスタを立て、自宅の ArgoCD から両方を管理する。
置き場所は「どこに縛られているか」で決める。終わったら構成を docs/ に移し、このファイルを消す。

## 置き場所

| 置き場所 | 置くもの |
|---|---|
| 自宅 | カメラ、Remo、NFS・RustFS、PostgreSQL、Harbor、dashboard、内部向けの Gateway、ArgoCD（両クラスタの管理） |
| OCI | 監視の集約（Grafana・VictoriaMetrics・vmalert・Alertmanager・Loki）、RSSHub と Redis、外からデータを取るバッチ（hitomi、market-collector）、公開する blog |

自宅には、OCI へメトリクスとログを送る Alloy と kube-state-metrics を残す。

## 使える資源（Always Free の枠を超えない）

- A1: 2 台 × 1 OCPU / 6GB（Ubuntu 24.04、公開 IP あり）。A1 の枠（月 1,500 OCPU 時間・9,000 GB 時間）を使い切っているので、シェイプは大きくしない
- ブートボリュームは 200GB を使い切っている。VM もボリュームも足さない
- AMD Micro（1GB）2 台は k8s には使わない

## OCI のクラスタ

- k3s（server 1 台 + agent 1 台）。flannel・kube-proxy・traefik・servicelb は無効にし、CNI は自宅と同じ Cilium
- k3s の版は自宅の Kubernetes と同じ minor。更新は system-upgrade-controller の Plan（Renovate が版を上げる）
- ノードは Tailscale で tailnet に参加（ACL は `tailscale/policy.hujson` に `tag:oci-k8s`）。API サーバーは tailnet 側だけ
- 公開するのは blog の 443 だけ（OCI の security list と Cilium の host firewall で絞る）

## つなぎ方

| 通信 | 方法 |
|---|---|
| 自宅の ArgoCD → OCI の API | Tailscale operator の egress |
| OCI → 自宅の PostgreSQL・api-hub | 自宅の Service を Tailscale operator で tailnet に公開 |
| OCI のノード → Harbor | tailnet と Split DNS |
| 自宅の Alloy → OCI の VictoriaMetrics・Loki | tailnet 経由の remote_write・push |
| インターネット → blog | A1 の公開 IP。証明書は Cloudflare の DNS-01 |

## 段階

0. 自作イメージの arm64 化（publish-harbor の buildx。Rust はクロスコンパイル）、A1 の Tailscale と ACL
1. k3s + Cilium、ArgoCD へのクラスタ登録、ESO・cert-manager
2. 監視を OCI へ移す。自宅は Alloy から送るだけにする（healthchecks.io のデッドマンスイッチは両クラスタに残す）
3. RSSHub と外向きのバッチを移す
4. blog を公開する

## 段階 2 の設計（監視を OCI へ）

| 置き場所 | 置くもの |
|---|---|
| 自宅（`platform/observability`） | vmagent（今の VictoriaMetrics の scrape の設定をそのまま使い、`site="home"` を付けて OCI に remote_write）、Alloy（ログと外形監視の送り先を OCI に変える）、kube-state-metrics |
| OCI（`oci/observability`） | VictoriaMetrics（OCI のクラスタ自身は `site="oci"` で scrape）、vmalert、Alertmanager（Slack・healthchecks.io）、Loki、Grafana（DB は今と同じ SQLite を写す）、kube-state-metrics |

- 通信: OCI の VictoriaMetrics（8428）・Loki（3100）・Grafana（3000）を OCI の Tailscale operator で tailnet に出し（`tag:oci-svc`）、自宅は egress（`tag:k8s-egress`）で送る
- Grafana の入口: `grafana.internal.qroksera.com`（自宅の Gateway → egress → OCI）と、自宅が止まったとき用の tailnet の Ingress（`grafana.tailf0e718.ts.net`）
- 自宅が止まったことは、OCI の vmalert が `site="home"` の系列が途絶えたことで通知する（`HomeSiteMetricsMissing`）（healthchecks.io のデッドマンスイッチは OCI の Alertmanager から）
- 移行: OCI 側を先に立てて並行で動かし、VictoriaMetrics の履歴（約 290MB）を export / import で移してから、自宅の VictoriaMetrics・vmalert・Alertmanager・Grafana・Loki を外す

## 進み具合

- 段階 0: 共通の publish の arm64 対応（#292、#294）、blog・market-collector・RSSHub の arm64 化、A1 の Tailscale（`oci-k8s-1` / `oci-k8s-2`、`tag:oci-k8s`）は済み。hitomi は段階 3 で（dav1d のクロスコンパイルと、サイドカーの `selenium/standalone-chrome` が amd64 専用）
- 段階 1: k3s `v1.37.3+k3s1` と Cilium（VXLAN）を入れ（`k3s-bootstrap.sh`）、自宅の ArgoCD に登録した（`argocd-register.sh`、egress `argocd/oci-k8s-api`）。完了
- 段階 2: OCI に ESO と Tailscale operator を入れ、監視一式を立てて並行運用し（#302、#304、#305）、メトリクスの履歴（30 日分、`site="home"` を付けて vmctl で）を移した。切り替え（自宅の VictoriaMetrics・vmalert・Alertmanager・Grafana・Loki を外す）は #306 で済んだ
- 段階 2 の残りの PostgreSQL のデータソース: 自宅の PostgreSQL と api-hub を tailnet に出し（#310）、OCI で同じ名前の Service を向けた（#311、#312）。済み
- 段階 3: rsshub と market-collector を OCI へ（#313）。hitomi は arm64 のイメージ（hitomi#47、dav1d のクロスコンパイル）とサイドカー（selenium の chromium 版）を用意して移す（この PR）
- 段階 2 の残り（履歴）
  - Grafana の SQLite を自宅から OCI に写す（切り替えの直前に手で）
  - Grafana の自宅の PostgreSQL のデータソース（registry、market）: 自宅の PostgreSQL を tailnet に出してつなぎ直す
  - 自宅が止まっても Grafana・VMUI を開ける入口: OCI に cert-manager（同じワイルドカード証明書）と Gateway（tailnet の `oci-gateway`）を置き（#307）、OCI の DNS（`oci-dns`）を tailnet の Split DNS に足した（#308）。済み

- 段階 4: blog を OCI に移し、Gateway public から blog.qroksera.com を出す（この PR）。Cloudflare のレコードは external-dns

## Git の外で変えたもの

- OCI の security list `always-free-public-security` に、同じサブネット（`10.20.1.0/24`）からの全通信の許可（ノード同士の API・kubelet・VXLAN・Cilium の health）
- 各ノードの iptables（`/etc/iptables/rules.v4`）に、`10.20.1.0/24` と Pod（`10.42.0.0/16`）からの受信の許可（スクリプトが入れる）
- OCI の security list `always-free-public-security`: 80 / 443 を Cloudflare の IP の範囲から受ける（段階 4）。自宅の IP からの SSH の 22 は外した（tailnet から入る）
