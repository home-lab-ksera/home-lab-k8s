# Python スクリプトを既製の仕組みに置き換える（残り）

フェーズ 1〜6 は実装済み（#243〜#248。経緯は git の履歴）。残りは次の 3 つ。終わったらこのファイルを消す。

## 1. Renovate の GitHub App にこのリポジトリを足す（ユーザーの操作）

自前の `renovate.yml` は消してあるので、足すまで更新の PR は作られない。
GitHub の Settings → Applications → Renovate → Repository access に `home-lab-k8s` を足す（org owner の操作が要る）。

**確認**: App が Dependency Dashboard を作り直す。次の patch の PR で CI が自動で走り、auto-merge が効く。

## 2. warning の朝のまとめを確かめる

2026-12-02 09:00 JST に、Slack に `[warning] 発火中 N 件` が 1 通届くこと（今は `ContainerMemoryNearLimit`（grafana）が発火する見込み）。
件数が多すぎたり、毎日同じものが届いて邪魔なら、アラートのしきい値か対象を直す。

## 3. admission の規則を Deny にする（2026-12-08 ごろ）

`manifests/core/admission/` の Binding は `[Warn, Audit]`。1 週間、違反が出ていないことを確かめてから `[Deny]` にする（別 PR）。

```bash
# control-plane で。何も出なければ違反なし
sudo grep -h 'validation.policy.admission.k8s.io/validation_failure' /var/log/kubernetes/audit/audit.log* | grep homelab | head
```

**リスク**: Deny にすると、ArgoCD の同期や operator が Service を作るのも止める。違反が出ていたら、規則か許可リストを直してから切り替える。
