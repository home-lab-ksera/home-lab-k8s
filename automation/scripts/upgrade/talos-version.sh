# shellcheck shell=bash
# Talos の目標版は repo 直下の talos-version.txt だけで決める（Renovate が PR で更新する）。

TALOS_VERSION_FILE="${TALOS_VERSION_FILE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/talos-version.txt}"

# talos-version.txt の版（例: v1.15.0）を出力する。
read_talos_version() {
  local version
  if [[ ! -f "$TALOS_VERSION_FILE" ]]; then
    log_error "talos-version.txt が見つかりません: $TALOS_VERSION_FILE"
    return 1
  fi
  version="$(<"$TALOS_VERSION_FILE")"
  version="${version//[[:space:]]/}"
  if [[ ! "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    log_error "talos-version.txt の形式が不正です（例: v1.15.0）: '${version}'"
    return 1
  fi
  printf '%s\n' "$version"
}

# v1.15.0 -> 1.15
talos_minor() {
  local version="${1#v}"
  printf '%s\n' "${version%.*}"
}
