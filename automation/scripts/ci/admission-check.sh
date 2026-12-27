#!/usr/bin/env bash
# manifests/core/admission/ の ValidatingAdmissionPolicy を、描画結果に kyverno CLI で当てる。
# クラスタの API サーバーと同じ定義で、マージの前に違反を見つける。
#   admission-check.sh <描画結果の *.yaml を置いたディレクトリ>
# kyverno CLI は CRD の kind を扱えないので、組み込みの API の kind だけを渡す（Application と Rollout の規則は gitops-check.py）。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
rendered_dir="${1:?描画結果のディレクトリを指定してください}"
builtin_dir="$(mktemp -d)"
trap 'rm -rf "$builtin_dir"' EXIT

policies=()
while IFS= read -r policy; do
  policies+=("$policy")
done < <(find "$ROOT_DIR/manifests/core/admission" -name '*.yaml' ! -name kustomization.yaml | sort)

# kyverno CLI は同じリソースが 2 度出てくると止まるので、kustomization ごとに当てる。違反があると終了コード 1。
failed=0
for file in "$rendered_dir"/*.yaml; do
  # OCI の k3s 向け（*-oci.yaml）は、自宅の admission の規則の対象外。
  [[ "$file" == *-oci.yaml ]] && continue
  builtin="$builtin_dir/$(basename "$file")"
  yq 'select(.apiVersion == "v1" or .apiVersion == "apps/v1" or .apiVersion == "batch/v1" or .apiVersion == "networking.k8s.io/v1")' \
    "$file" >"$builtin"
  [[ -s "$builtin" ]] || continue
  if ! output="$(kyverno apply "${policies[@]}" --resource "$builtin" --remove-color 2>&1)"; then
    printf '%s\n' "$output" | grep -v '^Applying\|^$' >&2
    failed=1
  fi
done
if ((failed)); then
  echo "[NG] admission policy に違反しています（manifests/core/admission/）" >&2
  exit 1
fi
echo "[OK] admission policy"
