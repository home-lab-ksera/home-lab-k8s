#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

log_section() {
  echo ""
  echo "== $1 =="
}

require_command() {
  local command_name="$1"
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo "${command_name} not found" >&2
    exit 1
  fi
}

log_section "GitHub Actions workflow validation"
require_command actionlint
# シェル/Pythonの検証とは分け、workflow構文とcontextの利用可能範囲を検証する。
actionlint -shellcheck= -pyflakes= "$ROOT_DIR"/.github/workflows/*.yml

log_section "Setup behavior tests (isolated stubs)"
require_command python3
python3 -m unittest discover -s "$ROOT_DIR/automation/tests/setup" -v

log_section "Observability report tests (no network)"
python3 -m unittest discover -s "$ROOT_DIR/automation/tests/observability" -v

log_section "Observability alert rule tests"
require_command promtool
promtool test rules "$ROOT_DIR"/automation/tests/observability/*.test.yaml

log_section "GitOps validation regression tests"
python3 -m unittest discover -s "$ROOT_DIR/automation/tests/ci" -v

log_section "PostgreSQL credential reconciliation tests"
python3 -m unittest discover -s "$ROOT_DIR/automation/tests/postgresql" -v

log_section "Shellcheck"
require_command shellcheck

mapfile -t sh_files < <(find "$ROOT_DIR/automation" -name '*.sh' -print)
if ((${#sh_files[@]})); then
  shellcheck -S error -x "${sh_files[@]}"
else
  echo "No shell scripts found under automation/"
fi

log_section "Yamllint"
require_command yamllint

# 同梱した chart と Gateway API の公式配布 CRD は upstream のまま置くため対象外にする。
mapfile -t yaml_files < <(
  find \
    "$ROOT_DIR/manifests" \
    "$ROOT_DIR/automation/infrastructure" \
    -path '*/charts/*' -prune -o \
    -path '*/vendor-charts/*' -prune -o \
    -path '*/gateway-api/standard-install-*.yaml' -prune -o \
    \( -name '*.yaml' -o -name '*.yml' \) -print
)
if ((${#yaml_files[@]})); then
  yamllint -f parsable -c "$ROOT_DIR/.yamllint.yml" "${yaml_files[@]}"
else
  echo "No YAML files found for yamllint"
fi

require_command kustomize
require_command python3
if ! python3 -c 'import yaml' >/dev/null 2>&1; then
  echo "python3 PyYAML not found" >&2
  exit 1
fi

log_section "GitOps references and registration"
python3 "$ROOT_DIR/automation/scripts/ci/gitops-check.py"

log_section "Markdown links and anchors"
python3 "$ROOT_DIR/automation/scripts/ci/check-markdown-links.py"

log_section "Kubeconform"
require_command kubeconform
require_command helm

schema_dir="$(mktemp -d)"
trap 'rm -rf "$schema_dir"' EXIT
# Application が指す Helm chart の CRD を、その版のまま取り出して使う。
python3 "$ROOT_DIR/automation/scripts/ci/chart-crd-schemas.py" "$ROOT_DIR" "$schema_dir"

kubeconform_schema_locations=(
  -schema-location "$schema_dir/{{ .ResourceKind }}_{{ .ResourceAPIVersion }}.json"
  -schema-location default
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{ .Group }}/{{ .ResourceKind }}_{{ .ResourceAPIVersion }}.json'
)
kubeconform_cache="${KUBECONFORM_CACHE:-$HOME/.cache/kubeconform}"
mkdir -p "$kubeconform_cache"

# schema のダウンロードは GitHub の一時的な失敗で落ちることがあるので、その場合だけ再試行する。
run_kubeconform() {
  local rendered="$1" attempt output error
  output="$(mktemp)"
  error="$(mktemp)"
  for attempt in 1 2 3; do
    if kubeconform \
      -strict \
      -ignore-missing-schemas \
      -cache "$kubeconform_cache" \
      "${kubeconform_schema_locations[@]}" <"$rendered" >"$output" 2>"$error"; then
      cat "$output"
      cat "$error" >&2
      rm -f "$output" "$error"
      return 0
    fi
    cat "$output"
    cat "$error" >&2
    if (( attempt < 3 )) && grep -q 'failed downloading schema' "$output" "$error"; then
      echo "kubeconform の schema 取得に失敗しました。再試行します（${attempt}/3）" >&2
      sleep $((attempt * 5))
      continue
    fi
    rm -f "$output" "$error"
    return 1
  done
}

rendered_dir="$schema_dir/rendered"
mkdir -p "$rendered_dir"
render_index=0
while IFS= read -r kfile; do
  kdir="$(dirname "$kfile")"
  echo "kustomize build --enable-helm $kdir | kubeconform"
  render_index=$((render_index + 1))
  # OCI の k3s に配るもの（manifests/oci、ExternalSecret の oci）には自宅の admission の規則が無いので、検査の対象から外す（-oci を付ける）。
  rendered="$rendered_dir/$render_index.yaml"
  case "$kdir" in
    "$ROOT_DIR"/manifests/oci/* | "$ROOT_DIR"/manifests/platform/secrets/external-secrets/oci) rendered="$rendered_dir/$render_index-oci.yaml" ;;
  esac
  kustomize build --enable-helm "$kdir" >"$rendered"
  run_kubeconform "$rendered"
done < <(find "$ROOT_DIR/manifests" -name kustomization.yaml -not -path '*/charts/*' -print)

log_section "Admission policies"
"$ROOT_DIR/automation/scripts/ci/admission-check.sh" "$rendered_dir"

log_section "Consistency checks"
if [[ -f "$ROOT_DIR/docs/gitops.md" ]] && grep -q 'docs/gitops.md' "$ROOT_DIR/README.md"; then
  echo "[OK] README の Application 一覧リンク先が存在します"
else
  echo "[NG] README の Application 一覧リンクが不正です" >&2
  exit 1
fi
