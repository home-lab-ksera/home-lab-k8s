#!/usr/bin/env python3
"""GitOps の参照切れ、bootstrap への登録漏れ、Application どうしの重なりを検出する。

クラスタで守れる規則（Service の公開、:latest、prune）は manifests/core/admission/ の ValidatingAdmissionPolicy にある。
ここには、ファイルの置き場所や Application の組み合わせのように、1 つのリソースを見るだけでは分からないものを置く。
"""

from pathlib import Path
import subprocess
import sys

import yaml

ROOT = Path(__file__).resolve().parents[3]
REPO_URL = "https://github.com/home-lab-ksera/home-lab-k8s.git"
# 同じディレクトリを見てよい Application（argocd-projects は AppProject のファイルだけを include する）。
SHARED_SOURCE_PATHS = {"manifests/platform/argocd-config"}
# 消したくないリソースは Application の prune: false ではなく、リソースに Prune=false を付ける。
ARGOCD_CRD_PRUNE_ANNOTATION = "argocd.argoproj.io/sync-options"
ARGOCD_CRD_PRUNE_VALUE = "Prune=false"
CLUSTER_SCOPED_KINDS = {
    "Namespace", "ClusterRole", "ClusterRoleBinding", "CustomResourceDefinition", "StorageClass", "PriorityClass",
    "ClusterSecretStore", "ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding",
    "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration", "PersistentVolume",
    "CiliumClusterwideNetworkPolicy", "Bundle",
    "ClusterComplianceReport", "ClusterVulnerabilityReport", "ClusterConfigAuditReport",
    "ClusterRbacAssessmentReport", "ClusterInfraAssessmentReport", "ClusterSbomReport",
}
EXTERNAL_SECRETS_DIR = "manifests/platform/secrets/external-secrets/"


def applications(base):
    for path in sorted(base.rglob("*")):
        if path.suffix not in {".yaml", ".yml"}:
            continue
        for doc in yaml.safe_load_all(path.read_text()):
            if isinstance(doc, dict) and doc.get("kind") == "Application":
                yield path, doc


def yaml_docs(root):
    for path in sorted((root / "manifests").rglob("*.yaml")):
        if "/charts/" in path.as_posix() or "/vendor-charts/" in path.as_posix():
            continue
        for doc in yaml.safe_load_all(path.read_text()):
            if isinstance(doc, dict):
                yield path, doc


def render(path):
    result = subprocess.run(["kustomize", "build", "--enable-helm", str(path)],
                            capture_output=True, text=True, check=False, timeout=300)
    # 描画結果は Secret を含みうるので、失敗時も stderr の先頭行だけを使う。
    return result.returncode, result.stdout, (result.stderr.strip().splitlines() or [""])[0]


def check_collisions(root, declared, issues):
    """同じクラスタの同じリソースを 2 つの Application が持っていないか（ArgoCD では互いに上書きし合う）。
    別のクラスタ（destination の name / server）に置くものは衝突ではない。"""
    owners = {}
    for path, app in declared:
        spec = app.get("spec", {})
        source = spec.get("source") or {}
        source_path = source.get("path")
        if (not isinstance(source_path, str) or source.get("directory")
                or not (root / source_path / "kustomization.yaml").is_file()):
            continue
        name = app["metadata"]["name"]
        code, stdout, stderr = render(root / source_path)
        if code:
            issues.append(f"{name}: failed to render {source_path}: {stderr}")
            continue
        destination = spec.get("destination") or {}
        default_namespace = destination.get("namespace", "")
        cluster = destination.get("name") or destination.get("server") or "https://kubernetes.default.svc"
        for doc in yaml.safe_load_all(stdout):
            if not isinstance(doc, dict) or not doc.get("kind"):
                continue
            meta = doc.get("metadata") or {}
            # クラスタ単位のリソース（Namespace など）には、Application の既定の namespace を当てはめない。
            namespace = "" if doc["kind"] in CLUSTER_SCOPED_KINDS else (meta.get("namespace") or default_namespace)
            # kyverno CLI は CRD の kind を扱えないため、Rollout の :latest はここで見る（VAP と同じ規則）。
            if doc["kind"] == "Rollout" and namespace != "sandbox":
                pod = ((doc.get("spec") or {}).get("template") or {}).get("spec") or {}
                containers = (pod.get("containers") or []) + (pod.get("initContainers") or [])
                if any(str(c.get("image", "")).startswith("harbor.internal.qroksera.com/")
                       and str(c.get("image", "")).endswith(":latest") for c in containers):
                    issues.append(f"{name}: Rollout {namespace}/{meta.get('name', '')} uses first-party :latest outside sandbox")
            key = (cluster, doc["kind"], namespace, meta.get("name", ""))
            owners.setdefault(key, set()).add(name)
    for (cluster, kind, namespace, name), apps in sorted(owners.items()):
        if len(apps) > 1:
            where = "" if cluster == "https://kubernetes.default.svc" else f" in cluster {cluster}"
            issues.append(f"{kind}/{namespace}/{name}{where} is rendered by more than one Application: {', '.join(sorted(apps))}")


def check(root, collisions=True):
    issues = []
    bootstrap = root / "manifests/bootstrap"
    declared = list(applications(bootstrap))
    owned_paths = set()
    source_paths = {}
    for path, doc in yaml_docs(root):
        if doc.get("kind") == "ExternalSecret" and not path.relative_to(root).as_posix().startswith(EXTERNAL_SECRETS_DIR):
            issues.append(f"{path.relative_to(root)}: ExternalSecret must live under {EXTERNAL_SECRETS_DIR}")
    for path, app in declared:
        label = f"{path.relative_to(root)}: {app['metadata']['name']}"
        if ((app.get("spec", {}).get("syncPolicy") or {}).get("automated") or {}).get("prune") is False:
            issues.append(f"{label}: Application must use prune: true (protect resources with Prune=false instead)")
        spec = app.get("spec", {})
        sources = spec.get("sources") or [spec.get("source", {})]
        for source in sources:
            if source.get("repoURL", "").removesuffix(".git") != REPO_URL.removesuffix(".git"):
                continue
            if source.get("targetRevision") != "HEAD":
                issues.append(f"{label}: local source targetRevision must be HEAD")
            source_path = source.get("path")
            # values 専用の multi-source はディレクトリをレンダリングしない。
            if source_path is None and source.get("ref"):
                continue
            if not isinstance(source_path, str) or not source_path:
                issues.append(f"{label}: local source path is required")
                continue
            target = (root / source_path).resolve()
            if not target.is_relative_to(root.resolve()) or not target.is_dir():
                issues.append(f"{label}: source path does not exist inside repository: {source_path}")
                continue
            owned_paths.add(target)
            if source_path in source_paths and source_path not in SHARED_SOURCE_PATHS:
                issues.append(f"{label}: source path {source_path} is also used by {source_paths[source_path]}")
            source_paths.setdefault(source_path, app["metadata"]["name"])
            if path.parent.name == "user-apps" and not source_path.startswith("manifests/apps/"):
                issues.append(f"{label}: user app must point to manifests/apps/<app>: {source_path}")
            directory = source.get("directory")
            if directory is not None:
                # 現行 repo の単一ファイル include を検証。未対応の glob は黙って通さない。
                include = directory.get("include")
                if not isinstance(include, str) or any(c in include for c in "*?[]{}"):
                    issues.append(f"{label}: directory.include must name one explicit YAML file")
                else:
                    included = (target / include).resolve()
                    if not included.is_relative_to(target) or not included.is_file():
                        issues.append(f"{label}: directory.include file is missing: {include}")
            elif not any((target / name).is_file() for name in ("kustomization.yaml", "kustomization.yml", "Kustomization", "Chart.yaml")):
                issues.append(f"{label}: source has no Kustomization or Chart.yaml: {source_path}")

    for app_dir in sorted((root / "manifests/apps").iterdir()):
        if app_dir.is_dir() and any(app_dir.iterdir()) and app_dir.resolve() not in owned_paths:
            issues.append(f"{app_dir.relative_to(root)}: no bootstrap Application owns this app")

    # 個々のファイルの存在だけでなく、実際に root が同期する集合を確認する。
    result = subprocess.run(
        ["kustomize", "build", str(bootstrap / "applications")],
        capture_output=True, text=True, check=False,
    )
    if result.returncode:
        issues.append(f"bootstrap render failed: {result.stderr.strip()}")
        return issues
    rendered = {
        (doc.get("metadata", {}).get("namespace", "argocd"), doc["metadata"]["name"])
        for doc in yaml.safe_load_all(result.stdout)
        if isinstance(doc, dict) and doc.get("kind") == "Application"
    }
    for path, app in declared:
        if path == bootstrap / "app-of-apps.yaml":
            continue
        metadata = app["metadata"]
        if (metadata.get("namespace", "argocd"), metadata["name"]) not in rendered:
            issues.append(f"{path.relative_to(root)}: Application is not included in bootstrap kustomization")
    if collisions:
        check_collisions(root, declared, issues)
    check_argocd_crds(root, declared, issues)
    return issues


def check_argocd_crds(root, declared, issues):
    """argocd-core が持つ CRD は、消えると全 Application が消えるので Prune=false が付いているか確認する。"""
    for _, app in declared:
        if app["metadata"]["name"] != "argocd-core":
            continue
        source_path = (app.get("spec", {}).get("source") or {}).get("path")
        if not isinstance(source_path, str) or not (root / source_path / "kustomization.yaml").is_file():
            continue
        code, stdout, stderr = render(root / source_path)
        if code:
            issues.append(f"argocd-core: failed to render {source_path}: {stderr}")
            return
        for doc in yaml.safe_load_all(stdout):
            if not isinstance(doc, dict) or doc.get("kind") != "CustomResourceDefinition":
                continue
            annotations = (doc.get("metadata") or {}).get("annotations") or {}
            if annotations.get(ARGOCD_CRD_PRUNE_ANNOTATION) != ARGOCD_CRD_PRUNE_VALUE:
                issues.append(
                    f"argocd-core: CustomResourceDefinition/{doc['metadata']['name']} must set "
                    f"{ARGOCD_CRD_PRUNE_ANNOTATION}: {ARGOCD_CRD_PRUNE_VALUE}"
                )


def main():
    issues = check(ROOT)
    for issue in issues:
        print(f"[NG] {issue}", file=sys.stderr)
    if not issues:
        print("[OK] GitOps references and registration")
    return bool(issues)


if __name__ == "__main__":
    sys.exit(main())
