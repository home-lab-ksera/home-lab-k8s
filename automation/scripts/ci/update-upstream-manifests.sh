#!/usr/bin/env bash
# 同梱している upstream の配布物（Gateway API の CRD と system-upgrade-controller）を最新のリリースに合わせる。
# 更新したファイルをその場で書き換える。PR の作成は .github/workflows/upstream-manifests.yml が行う。
# Renovate はファイルの取得ができないため、版の確認と取り込みをここで行う。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
GATEWAY_DIR="$ROOT_DIR/manifests/infrastructure/networking/nginx-gateway-fabric/gateway-api"
SYSTEM_UPGRADE_DIR="$ROOT_DIR/manifests/oci/platform/system-upgrade"

require_command() {
  local command_name="$1"
  command -v "$command_name" >/dev/null 2>&1 || { echo "$command_name not found" >&2; exit 1; }
}

latest_tag() {
  gh api "repos/$1/releases/latest" --jq '.tag_name'
}

download() {
  local url="$1" output="$2" tmp
  tmp="$(mktemp)"
  curl -fsSL --retry 3 "$url" -o "$tmp"
  [[ -s "$tmp" ]] || { echo "空のファイルです: $url" >&2; rm -f "$tmp"; exit 1; }
  mv "$tmp" "$output"
}

update_gateway_api() {
  local kustomization="$GATEWAY_DIR/kustomization.yaml"
  local readme="$GATEWAY_DIR/README.md"
  local current latest version old_file new_file
  current="$(sed -n 's/.*standard-install-v\([0-9][0-9.]*\)\.yaml.*/\1/p' "$kustomization" | head -n 1)"
  [[ -n "$current" ]] || { echo "Gateway API の版を $kustomization から読めません" >&2; exit 1; }
  latest="$(latest_tag kubernetes-sigs/gateway-api)"
  version="${latest#v}"
  if [[ "$version" == "$current" ]]; then
    echo "Gateway API: $current のまま"
    return 0
  fi
  old_file="standard-install-v${current}.yaml"
  new_file="standard-install-v${version}.yaml"
  download "https://github.com/kubernetes-sigs/gateway-api/releases/download/${latest}/standard-install.yaml" "$GATEWAY_DIR/$new_file"
  grep -q '^kind: CustomResourceDefinition' "$GATEWAY_DIR/$new_file" || { echo "Gateway API の CRD が入っていません: $latest" >&2; exit 1; }
  rm -f "$GATEWAY_DIR/$old_file"
  sed -i "s/${old_file}/${new_file}/g; s/v${current}/v${version}/g" "$kustomization" "$readme"
  echo "Gateway API: $current -> $version"
}

update_system_upgrade_controller() {
  local kustomization="$SYSTEM_UPGRADE_DIR/kustomization.yaml"
  local current latest
  current="$(sed -n 's/.*v\([0-9][0-9.]*\) の crd\.yaml.*/\1/p' "$kustomization" | head -n 1)"
  [[ -n "$current" ]] || { echo "system-upgrade-controller の版を $kustomization から読めません" >&2; exit 1; }
  latest="$(latest_tag rancher/system-upgrade-controller)"
  if [[ "$latest" == "v${current}" ]]; then
    echo "system-upgrade-controller: v${current} のまま"
    return 0
  fi
  download "https://github.com/rancher/system-upgrade-controller/releases/download/${latest}/crd.yaml" "$SYSTEM_UPGRADE_DIR/crd.yaml"
  download "https://github.com/rancher/system-upgrade-controller/releases/download/${latest}/system-upgrade-controller.yaml" "$SYSTEM_UPGRADE_DIR/system-upgrade-controller.yaml"
  grep -q '^kind: CustomResourceDefinition' "$SYSTEM_UPGRADE_DIR/crd.yaml" || { echo "crd.yaml の内容が想定と違います: $latest" >&2; exit 1; }
  grep -q "rancher/system-upgrade-controller:${latest}" "$SYSTEM_UPGRADE_DIR/system-upgrade-controller.yaml" || { echo "system-upgrade-controller.yaml のイメージが $latest ではありません" >&2; exit 1; }
  sed -i "s/v${current}/v${latest#v}/g" "$kustomization"
  echo "system-upgrade-controller: v${current} -> ${latest}"
}

require_command gh
require_command curl
update_gateway_api
update_system_upgrade_controller
