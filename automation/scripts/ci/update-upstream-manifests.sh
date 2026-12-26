#!/usr/bin/env bash
# 同梱している upstream の配布物（Gateway API の CRD、system-upgrade-controller、Harbor の chart）を最新のリリースに合わせる。
# 更新したファイルをその場で書き換える。PR の作成は .github/workflows/upstream-manifests.yml が行う。
# Renovate はファイルの取得ができないため、版の確認と取り込みをここで行う。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
GATEWAY_DIR="$ROOT_DIR/manifests/infrastructure/networking/nginx-gateway-fabric/gateway-api"
SYSTEM_UPGRADE_DIR="$ROOT_DIR/manifests/oci/platform/system-upgrade"
HARBOR_DIR="$ROOT_DIR/manifests/platform/harbor"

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

update_harbor_chart() {
  local kustomization="$HARBOR_DIR/kustomization.yaml"
  local vendor_dir="$HARBOR_DIR/vendor-charts"
  local current latest tmp
  current="$(sed -n 's/^    version: \([0-9][0-9.]*\)$/\1/p' "$kustomization" | head -n 1)"
  [[ -n "$current" ]] || { echo "Harbor chart の版を $kustomization から読めません" >&2; exit 1; }
  latest="$(curl -fsSL --retry 3 https://helm.goharbor.io/index.yaml | python3 -c '
import re, sys
versions = []
in_harbor = False
for line in sys.stdin:
    if re.fullmatch(r"    name: harbor\s*", line):
        in_harbor = True
    elif in_harbor and re.match(r"    version: ", line):
        versions.append(line.split(":", 1)[1].strip())
        in_harbor = False
if not versions:
    sys.exit("Harbor chart の版を index.yaml から読めません")
versions.sort(key=lambda v: tuple(int(x) for x in v.split(".")))
print(versions[-1])
')"
  if [[ "$latest" == "$current" ]]; then
    echo "Harbor chart: $current のまま"
    return 0
  fi
  tmp="$(mktemp)"
  download "https://helm.goharbor.io/harbor-${latest}.tgz" "$tmp"
  tar -tzf "$tmp" | grep -qx 'harbor/Chart.yaml' || { echo "Harbor chart の内容が想定と違います: $latest" >&2; rm -f "$tmp"; exit 1; }
  rm -rf "$vendor_dir/harbor"
  mkdir -p "$vendor_dir"
  tar -xzf "$tmp" -C "$vendor_dir"
  rm -f "$tmp"
  sed -i "s/^    version: .*/    version: ${latest}/" "$kustomization"
  echo "Harbor chart: $current -> $latest"
}

require_command gh
require_command curl
require_command python3
require_command tar
update_gateway_api
update_system_upgrade_controller
update_harbor_chart
