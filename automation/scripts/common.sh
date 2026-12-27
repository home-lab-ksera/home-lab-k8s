# shellcheck shell=bash
# automation のスクリプトが共有する部品: ログ、settings.toml の読み込み、Talos と kubectl の入口。
# source すると settings.toml（なければ何もしない）を読み込む。

_COMMON_AUTOMATION_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log_status() { printf '📋 %s\n' "$*"; }
log_info() { printf 'ℹ️ %s\n' "$*"; }
log_success() { printf '✅ %s\n' "$*"; }
log_warning() { printf '⚠️ %s\n' "$*"; }
log_error() { printf '❌ %s\n' "$*" >&2; }

# settings.toml の [section] の key = "value" を SECTION_KEY という環境変数にする。
# 配列は読まない。すでに環境変数に値があれば、そちらを優先する。
load_settings() {
  local file="${K8S_SETTINGS_FILE:-$_COMMON_AUTOMATION_DIR/settings.toml}"
  local line section="" key value name
  [[ -f "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*\[([A-Za-z0-9_]+)\][[:space:]]*$ ]]; then
      section="${BASH_REMATCH[1]}"
      continue
    fi
    [[ -n "$section" && "$line" =~ ^[[:space:]]*([A-Za-z0-9_]+)[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"
    value="${BASH_REMATCH[2]}"
    case "$value" in
      \"*) value="${value#\"}"; value="${value%%\"*}" ;;
      \'*) value="${value#\'}"; value="${value%%\'*}" ;;
      \[*) continue ;;
      *) value="${value%%#*}"; value="${value%"${value##*[![:space:]]}"}" ;;
    esac
    name="${section^^}_${key^^}"
    [[ -n "${!name:-}" ]] || export "$name=$value"
  done <"$file"
}

# get_config <section> <key> [既定値]
get_config() {
  local name="${1^^}_${2^^}"
  printf '%s\n' "${!name:-${3:-}}"
}

control_plane_ip() {
  get_config network control_plane_ip 192.168.122.10
}

# Talos と Kubernetes の目標版は Tuppr の CR が正本（Renovate が版を上げる）。
talos_upgrade_file() {
  printf '%s\n' "${TALOS_UPGRADE_FILE:-$_COMMON_AUTOMATION_DIR/../manifests/platform/tuppr/talos-upgrade.yaml}"
}

kubernetes_upgrade_file() {
  printf '%s\n' "${KUBERNETES_UPGRADE_FILE:-$_COMMON_AUTOMATION_DIR/../manifests/platform/tuppr/kubernetes-upgrade.yaml}"
}

read_upgrade_version() {
  local kind="$1" file="$2" version
  version="$(sed -n 's/^[[:space:]]*version:[[:space:]]*\(v[0-9][0-9.]*\)[[:space:]]*$/\1/p' "$file" | head -n 1)"
  if [[ ! "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    log_error "${kind} の版を ${file} から読めません（例: v1.15.0）"
    return 1
  fi
  printf '%s\n' "$version"
}

# Talos の目標版（例: v1.15.0）。TalosUpgrade の CR から読む。
read_talos_version() {
  read_upgrade_version "Talos" "$(talos_upgrade_file)"
}

# Kubernetes の目標版（例: v1.38.0）。KubernetesUpgrade の CR から読む。
read_kubernetes_version() {
  read_upgrade_version "Kubernetes" "$(kubernetes_upgrade_file)"
}

# v1.38.0 -> 1.38（kubectl の APT チャンネル用）
kubernetes_minor() {
  local version="${1#v}"
  printf '%s\n' "${version%.*}"
}

# Talos の API 設定。gen config の talosconfig を ~/.talos/config に置く（docs/bootstrap.md）。
talosconfig_path() {
  printf '%s\n' "${TALOSCONFIG:-$HOME/.talos/config}"
}

# kubeconfig のパス（最初の 1 つ）。talosctl kubeconfig が ~/.kube/config に書く。
kubeconfig_path() {
  local path="${KUBECONFIG:-$HOME/.kube/config}"
  printf '%s\n' "${path%%:*}"
}

# ホストの kubeconfig で kubectl を実行する。
cp_kubectl() {
  kubectl "$@"
}

# control-plane 向けの talosctl（talosconfig と接続先を指定して実行する）。
talosctl_cp() {
  local ip
  ip="$(control_plane_ip)"
  talosctl --talosconfig "$(talosconfig_path)" --endpoints "$ip" --nodes "$ip" "$@"
}

# ノード（IP）向けの talosctl。talosctl は接続先（--endpoints）と対象（--nodes）の両方が要る。
talosctl_node() {
  local ip="$1"
  shift
  talosctl --talosconfig "$(talosconfig_path)" --endpoints "$ip" --nodes "$ip" "$@"
}

# ノード（IP）の Talos の版（例: v1.15.0）。取れなければ空で返す。
talos_node_version() {
  talosctl_node "$1" version --short 2>/dev/null \
    | awk '/^Server:/ { server = 1 } server && $1 == "Tag:" { print $2; exit }'
}

load_settings
