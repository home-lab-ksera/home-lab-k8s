# shellcheck shell=bash
# automation のスクリプトが共有する部品: ログ、settings.toml の読み込み、ノードへの SSH。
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

# ノードへの ssh コマンドを配列に入れる。使い方: k8s_ssh <配列名> <IP> [追加の ssh オプション...]
k8s_ssh() {
  local -n _k8s_ssh_out="$1"
  local key
  key="$(get_config kubernetes ssh_key_path "")"
  _k8s_ssh_out=(ssh -T -o StrictHostKeyChecking=no -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=15 "${@:3}")
  [[ -z "$key" ]] || _k8s_ssh_out+=(-i "$key")
  _k8s_ssh_out+=("$(get_config kubernetes user k8suser)@$2")
}

# control-plane の admin.conf で kubectl を実行する。引数はリモートのシェルで解釈される。
cp_kubectl() {
  local cp_ssh
  k8s_ssh cp_ssh "$(control_plane_ip)"
  "${cp_ssh[@]}" "sudo KUBECONFIG=/etc/kubernetes/admin.conf kubectl $*"
}

load_settings
