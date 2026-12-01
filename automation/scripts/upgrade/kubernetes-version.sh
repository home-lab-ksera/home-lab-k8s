# shellcheck shell=bash
# Kubernetes の目標版は repo 直下の kubernetes-version.txt だけで決める（Renovate が PR で更新する）。

KUBERNETES_VERSION_FILE="${KUBERNETES_VERSION_FILE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/kubernetes-version.txt}"

# kubernetes-version.txt の版（例: v1.36.0）を出力する。
read_kubernetes_version() {
  local version
  if [[ ! -f "$KUBERNETES_VERSION_FILE" ]]; then
    log_error "kubernetes-version.txt が見つかりません: $KUBERNETES_VERSION_FILE"
    return 1
  fi
  version="$(<"$KUBERNETES_VERSION_FILE")"
  version="${version//[[:space:]]/}"
  if [[ ! "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    log_error "kubernetes-version.txt の形式が不正です（例: v1.36.0）: '${version}'"
    return 1
  fi
  printf '%s\n' "$version"
}

# v1.36.2 -> 1.36
kubernetes_minor() {
  local version="${1#v}"
  printf '%s\n' "${version%.*}"
}
