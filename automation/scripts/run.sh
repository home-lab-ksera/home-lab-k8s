#!/usr/bin/env bash
# Makefile から呼ぶ各段階の入口。各段階の出力は automation/run.log にも追記する。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUTOMATION_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RUN_LOG="${K8S_RUN_LOG:-$AUTOMATION_DIR/run.log}"

# shellcheck source=automation/scripts/common.sh
source "$SCRIPT_DIR/common.sh"

run_step() {
  local name="$1"
  shift
  {
    log_status "=== ${name} ($(date '+%Y-%m-%d %H:%M:%S')) ==="
    "$@"
  } 2>&1 | tee -a "$RUN_LOG"
  return "${PIPESTATUS[0]}"
}

ensure_sudo() {
  if ! sudo -v; then
    log_error "sudo権限の取得に失敗しました"
    exit 1
  fi
}

# 健全性ゲート。一時的に落ちるので、間をおいて再試行する。使い方: run_gate_with_retry <名前> <回数> <間隔（秒）>
run_gate_with_retry() {
  local label="$1" retries="$2" wait_seconds="$3" attempt
  for ((attempt = 1; attempt <= retries; attempt++)); do
    if run_step "$label (${attempt}/${retries})" "$SCRIPT_DIR/cluster-check.sh"; then
      return 0
    fi
    if ((attempt < retries)); then
      log_warning "$label 失敗。${wait_seconds}秒後に再試行します"
      sleep "$wait_seconds"
    fi
  done
  return 1
}

phase1() { ensure_sudo; run_step "Phase 1: VM" bash -c "cd '$AUTOMATION_DIR/host-setup' && ./setup-host.sh"; }
phase2() { run_step "Phase 2: Talos" bash -c "cd '$AUTOMATION_DIR/infrastructure' && ./clean-and-deploy.sh"; }
bootstrap() { run_step "Bootstrap: GitOps" "$AUTOMATION_DIR/platform/platform-deploy.sh"; }
phase5() { run_step "Phase 5: Verify" "$SCRIPT_DIR/verify.sh"; }

usage() {
  cat <<'USAGE'
Usage: automation/scripts/run.sh <phase>

  all            phase1 -> phase2 -> bootstrap -> phase5 を順番に実行
  phase1|vm      VMの構成（host-setup）
  phase2|k8s     k8sの構成（infrastructure）
  bootstrap      GitOps bootstrap（ArgoCD + root Application）
  phase5|verify  確認（verify）
  upgrade-safe   健全性ゲート → Talos と Kubernetes を目標の版へ更新 → 健全性ゲート
USAGE
}

case "${1:-all}" in
  all) phase1; phase2; bootstrap; phase5 ;;
  phase1|vm) phase1 ;;
  phase2|k8s) phase2 ;;
  bootstrap) bootstrap ;;
  phase5|verify) phase5 ;;
  upgrade-safe)
    # 事前: Renovate の反映中などの一時的な失敗を待つ
    run_gate_with_retry "Upgrade Gate: Pre" "$(get_config upgrade gate_retries 3)" "$(get_config upgrade gate_retry_wait_seconds 30)"
    run_step "Upgrade" "$SCRIPT_DIR/upgrade/upgrade.sh"
    # 事後: worker は 1 台なので、drain で止まった Harbor・DB とそれに頼る Pod の回復に数分かかる
    run_gate_with_retry "Upgrade Gate: Post" "$(get_config upgrade post_gate_retries 10)" "$(get_config upgrade post_gate_retry_wait_seconds 60)"
    ;;
  -h|--help|help) usage ;;
  *)
    log_error "不明なフェーズ: $1"
    usage
    exit 1
    ;;
esac
