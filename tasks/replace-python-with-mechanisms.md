# Python スクリプトを既製の仕組みに置き換える（残り）

フェーズ 1〜6 は実装済み（#243〜#248。経緯は git の履歴）。残りは次の 1 つ。終わったらこのファイルを消す。

## admission の規則を Deny にする（2026-12-08 ごろ）

`manifests/core/admission/` の Binding は `[Warn, Audit]`。1 週間、違反が出ていないことを確かめてから `[Deny]` にする（別 PR）。

```bash
# control-plane で。何も出なければ違反なし
sudo grep -h 'validation.policy.admission.k8s.io/validation_failure' /var/log/kubernetes/audit/audit.log* | grep homelab | head
```

**リスク**: Deny にすると、ArgoCD の同期や operator が Service を作るのも止める。違反が出ていたら、規則か許可リストを直してから切り替える。
