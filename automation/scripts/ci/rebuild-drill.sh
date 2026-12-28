#!/usr/bin/env bash
# 0 からの再構築訓練。GitHub-hosted の使い捨て runner で、本番と同じ phase1 → phase2 → bootstrap を通しで実行する。
# phase2 は名前に k8s を含む VM を削除するため、runner 以外では絶対に実行しない。
# 本番の Secret は渡さない。ESO の token はダミーで、Secret に依存しない Application の収束までを合格条件にする。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
DIAG_DIR="${RUNNER_TEMP:-/tmp}/rebuild-drill"
CONTROL_PLANE=192.168.122.10
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
export TALOSCONFIG="${TALOSCONFIG:-$HOME/.talos/config}"

if [[ "${GITHUB_ACTIONS:-}" != true || "${RUNNER_ENVIRONMENT:-}" != github-hosted ]]; then
  echo 'GitHub-hosted runner 専用です（phase2 は既存の VM を削除します）' >&2
  exit 1
fi

# Secret が無くても Synced / Healthy になるべき Application。
# Secret（Pulumi ESC）、Harbor のイメージ、Tailscale、Cloudflare に依存するものは含めない。
REQUIRED_HEALTHY=(
  bootstrap-root
  argocd-projects
  argocd-core
  local-path-provisioner
  nfs-subdir-external-provisioner
  core
  cilium
  metallb
  metrics-server
  metallb-config
  gateway-api
  nginx-gateway-fabric
  cert-manager
  external-secrets-operator
  reloader
  sandbox-config
  dns-core
  tuppr
  tuppr-config
)

# リポジトリにある Application の名前（bootstrap-root を含む）。
# ArgoCD は main（targetRevision: HEAD）の bootstrap から Application を作る。PR で足した Application は
# マージまで作られないので、PR では base ブランチの定義を数える。
expected_applications() {
  if [[ -n "${GITHUB_BASE_REF:-}" ]]; then
    git -C "$ROOT_DIR" fetch -q --depth 1 origin "$GITHUB_BASE_REF"
    git -C "$ROOT_DIR" grep -h -e '' FETCH_HEAD -- 'manifests/bootstrap/*.yaml'
  else
    find "$ROOT_DIR/manifests/bootstrap" -name '*.yaml' -exec cat {} +
  fi | awk '/^kind: Application$/ { k = 1; next } k && /^  name:/ { print $2; k = 0 }' | sort -u
}

application_table() {
  kubectl get applications.argoproj.io -n argocd -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.sync.status}{"\t"}{.status.health.status}{"\n"}{end}' \
    | sort
}

case "${1:-}" in
  preflight)
    mkdir -p "$DIAG_DIR"
    test -c /dev/kvm || { echo '/dev/kvm がありません。ネスト仮想化できる runner が必要です' >&2; exit 1; }
    # VM のディスクとイメージ置き場を空ける（runner に同梱の大きな SDK を消す）。
    sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache/CodeQL /usr/local/share/boost
    awk '/MemTotal/ { exit ($2 < 15 * 1024 * 1024) }' /proc/meminfo \
      || { echo 'メモリが 15GiB 未満です' >&2; exit 1; }
    test "$(df -Pk / | awk 'NR == 2 { print $4 }')" -ge $((30 * 1024 * 1024)) \
      || { echo 'ディスクの空きが 30GiB 未満です' >&2; df -h /; exit 1; }
    { uname -a; nproc; free -m; df -h /; } | tee "$DIAG_DIR/preflight.txt"
    ;;

  runner-prep)
    # 本番ホストにあって runner に無いものだけを用意する。
    # 1. NFS の共有。本番は setup-storage.sh で作るが、ディスクを操作するため訓練では使わない。
    # 起動直後の unattended-upgrades が dpkg のロックを持つことがあるので止めてから入れる。
    sudo systemctl stop unattended-upgrades 2>/dev/null || true
    sudo apt-get -o DPkg::Lock::Timeout=120 update -q
    sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y -q nfs-kernel-server
    sudo mkdir -p /mnt/k8s-storage/nfs-share
    sudo chmod 777 /mnt/k8s-storage/nfs-share
    echo '/mnt/k8s-storage/nfs-share 192.168.122.0/24(rw,sync,no_subtree_check,no_root_squash)' | sudo tee /etc/exports
    sudo systemctl restart nfs-kernel-server
    sudo exportfs -v
    sudo ss -ltn | grep -q ':2049 ' || { echo '::error::NFS サーバーが 2049 番で待ち受けていません' >&2; sudo systemctl status nfs-server --no-pager || true; exit 1; }
    # 2. Ubuntu 24.04 runner の virt-aa-helper は backing image の許可を作らないことがある。
    #    AppArmor は有効のまま、訓練の VM イメージだけを許可する。
    sudo mkdir -p /etc/apparmor.d/abstractions/libvirt-qemu.d
    sudo tee /etc/apparmor.d/abstractions/libvirt-qemu.d/rebuild-drill >/dev/null <<'APPARMOR'
/var/lib/libvirt/images/talos-base-*.qcow2 rk,
/var/lib/libvirt/images/k8s-*.qcow2 rwk,
/var/lib/libvirt/images/k8s-*-init-*.iso rk,
APPARMOR
    ;;

  phase1)
    "$ROOT_DIR/automation/scripts/run.sh" phase1
    ;;

  phase2)
    # phase1 で追加した libvirt グループは、再ログインの代わりに sg で反映する。
    # Harbor は無いので、machine config の RegistryAuthConfig にはダミーの値を入れる。
    HARBOR_PULL_USERNAME=rebuild-drill HARBOR_PULL_PASSWORD=rebuild-drill \
      sg libvirt -c "\"$ROOT_DIR/automation/scripts/run.sh\" phase2"
    kubectl wait --for=condition=Ready nodes --all --timeout=300s
    kubectl get nodes -o wide
    test "$(kubectl get nodes --no-headers | wc -l)" -eq 2
    # NFS に届かないと PVC が全部 Pending になり、原因が分かりにくい。ここで先に確かめる。
    kubectl apply -f - <<'POD'
apiVersion: v1
kind: Pod
metadata:
  name: nfs-check
  namespace: default
spec:
  restartPolicy: Never
  containers:
    - name: check
      image: busybox:1.36
      command: ["sh", "-c", "ls -la /mnt"]
      volumeMounts:
        - name: nfs
          mountPath: /mnt
  volumes:
    - name: nfs
      nfs:
        server: 192.168.122.1
        path: /mnt/k8s-storage/nfs-share
POD
    nfs_phase=""
    for _ in $(seq 1 24); do
      nfs_phase="$(kubectl get pod nfs-check -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      [[ "$nfs_phase" == "Succeeded" || "$nfs_phase" == "Failed" ]] && break
      sleep 5
    done
    if [[ "$nfs_phase" != "Succeeded" ]]; then
      echo '::error::VM から runner の NFS をマウントできません'
      kubectl describe pod nfs-check || true
      kubectl logs nfs-check || true
      kubectl delete pod nfs-check --ignore-not-found --wait=false >/dev/null || true
      sudo exportfs -v || true
      sudo ss -ltnp | grep -E ':(111|2049)\b' || true
      sudo iptables -S INPUT || true
      sudo nft list ruleset 2>/dev/null | grep -n -i -E 'chain|drop|reject|virbr' | head -80 || true
      exit 1
    fi
    kubectl delete pod nfs-check --ignore-not-found --wait=false >/dev/null || true
    # Secret の保存時暗号化（Talos の既定は secretbox）と、API サーバーの監査ログが効いているか。
    kubectl -n default create secret generic drill-encryption-check --from-literal=k=v >/dev/null
    snapshot="$DIAG_DIR/etcd-snapshot.db"
    rm -f "$snapshot"
    talosctl --talosconfig "$TALOSCONFIG" --endpoints "$CONTROL_PLANE" --nodes "$CONTROL_PLANE" etcd snapshot "$snapshot" >/dev/null
    grep -a -q 'k8s:enc:secretbox:v1:' "$snapshot" \
      || { echo '::error::Secret が保存時に暗号化されていません（automation/infrastructure/talos/patches/common.yaml）'; exit 1; }
    rm -f "$snapshot"
    audit_ok=0
    for _ in $(seq 1 12); do
      if talosctl --talosconfig "$TALOSCONFIG" --endpoints "$CONTROL_PLANE" --nodes "$CONTROL_PLANE" read /var/log/audit/kube/kube-apiserver.log 2>/dev/null | grep -q drill-encryption-check; then
        audit_ok=1
        break
      fi
      sleep 5
    done
    if [[ "$audit_ok" != 1 ]]; then
      echo '::error::API サーバーの監査ログに操作が残っていません（automation/infrastructure/talos/patches/controlplane.yaml）'
      exit 1
    fi
    kubectl -n default delete secret drill-encryption-check >/dev/null
    # Tuppr が次の版の image を解決できるよう、install image が machine config に入っているか。
    machine_config="$(talosctl --talosconfig "$TALOSCONFIG" --endpoints "$CONTROL_PLANE" --nodes "$CONTROL_PLANE" get machineconfig -o json | jq -r .spec)"
    grep -q 'factory.talos.dev/nocloud-installer/' <<<"$machine_config" \
      || { echo '::error::Talos の machine config に install image がありません（automation/infrastructure/clean-and-deploy.sh の --install-image）'; exit 1; }
    grep -q 'kind: ImageVerificationConfig' <<<"$machine_config" \
      || { echo '::error::Talos の machine config に ImageVerificationConfig がありません（automation/infrastructure/talos/patches/common.yaml）'; exit 1; }
    grep -q 'kind: NetworkDefaultActionConfig' <<<"$machine_config" \
      || { echo '::error::Talos の machine config に NetworkDefaultActionConfig がありません（automation/infrastructure/talos/patches/common.yaml）'; exit 1; }
    ;;

  bootstrap)
    PULUMI_ACCESS_TOKEN=rebuild-drill-without-secrets "$ROOT_DIR/automation/scripts/run.sh" bootstrap
    ;;

  converge)
    timeout_minutes="${CONVERGE_TIMEOUT_MINUTES:-45}"
    mapfile -t expected < <(expected_applications)
    deadline=$((SECONDS + timeout_minutes * 60))
    while :; do
      table="$(application_table 2>/dev/null || true)"
      missing=()
      for app in "${expected[@]}"; do
        grep -q "^${app}"$'\t' <<<"$table" || missing+=("$app")
      done
      unhealthy=()
      for app in "${REQUIRED_HEALTHY[@]}"; do
        # PR で足した Application は、ArgoCD が main を見るのでマージまで作られない。
        printf '%s\n' "${expected[@]}" | grep -qx "$app" || continue
        grep -q "^${app}"$'\t'"Synced"$'\t'"Healthy$" <<<"$table" || unhealthy+=("$app")
      done
      if [[ ${#missing[@]} -eq 0 && ${#unhealthy[@]} -eq 0 ]]; then
        break
      fi
      if (( SECONDS >= deadline )); then
        echo "::error::${timeout_minutes} 分以内に収束しませんでした"
        [[ ${#missing[@]} -gt 0 ]] && echo "作られていない Application: ${missing[*]}"
        [[ ${#unhealthy[@]} -gt 0 ]] && echo "Synced / Healthy でない Application: ${unhealthy[*]}"
        printf '%s\n' "$table" | column -t
        exit 1
      fi
      echo "待機中: 未作成 ${#missing[@]} / 未収束 ${#unhealthy[@]}（残り $(( (deadline - SECONDS) / 60 )) 分）"
      sleep 30
    done
    echo "全 ${#expected[@]} 個の Application が作られ、必須の ${#REQUIRED_HEALTHY[@]} 個が Synced / Healthy です"
    printf '%s\n' "$table" | column -t | tee "$DIAG_DIR/applications.txt"
    {
      echo "### 再構築訓練"
      echo
      echo "全 ${#expected[@]} 個の Application が作られ、Secret に依存しない ${#REQUIRED_HEALTHY[@]} 個が Synced / Healthy になりました。"
      echo
      echo '| Application | Sync | Health |'
      echo '|---|---|---|'
      awk -F '\t' '{ printf "| %s | %s | %s |\n", $1, $2, $3 }' <<<"$table"
    } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
    ;;

  collect)
    mkdir -p "$DIAG_DIR"
    sudo virsh list --all > "$DIAG_DIR/vms.txt" 2>&1 || true
    free -m > "$DIAG_DIR/runner-memory.txt" 2>&1 || true
    df -h / > "$DIAG_DIR/runner-disk.txt" 2>&1 || true
    # 秘密を含みうる state・全ログは保存しない。
    {
      timeout 60 kubectl get nodes -o wide
      echo
      timeout 60 kubectl top nodes
      echo
      timeout 60 kubectl get applications.argoproj.io -n argocd
      echo
      timeout 60 kubectl get pods -A -o wide
      echo
      timeout 60 kubectl top pods -A --sort-by=memory
    } > "$DIAG_DIR/kubernetes.txt" 2>&1 || true
    timeout 60 kubectl get events -A --sort-by=.lastTimestamp 2>&1 | tail -n 300 > "$DIAG_DIR/events.txt" || true
    ;;

  *)
    echo 'Usage: rebuild-drill.sh preflight|runner-prep|phase1|phase2|bootstrap|converge|collect' >&2
    exit 1
    ;;
esac
