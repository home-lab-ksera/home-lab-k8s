"""bootstrap の Application が指す Helm chart から CRD を取り出し、kubeconform のスキーマにする。

使い方: chart-crd-schemas.py <リポジトリのルート> <出力先>
出力先に `<kind を小文字>_<version>.json`（kubeconform の -schema-location の形）を書く。
chart の版を上げても、その版の CRD で検証できる（スキーマを Git に置かない）。
"""
import json
import subprocess
import sys
from pathlib import Path

import yaml

class Loader(yaml.SafeLoader):
    """Tuppr の CRD は enum に `default: =` を素で書くため、YAML 1.1 の value タグを文字列として読む。"""


Loader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: loader.construct_scalar(node))

root, output = map(Path, sys.argv[1:])
output.mkdir(parents=True, exist_ok=True)


def chart_sources():
    for path in sorted((root / "manifests/bootstrap/applications").rglob("*.yaml")):
        for doc in yaml.safe_load_all(path.read_text()):
            if not doc or doc.get("kind") != "Application":
                continue
            spec = doc["spec"]
            for source in spec.get("sources") or [spec.get("source") or {}]:
                if source.get("chart"):
                    yield path, source


def ensure_root_fields(schema):
    """CRD の openAPIV3Schema には apiVersion / kind / metadata が省略されることがある（kubeconform は全体を見る）。"""
    if not isinstance(schema, dict) or not isinstance(schema.get("properties"), dict):
        return schema
    props = schema["properties"]
    props.setdefault("apiVersion", {"type": "string"})
    props.setdefault("kind", {"type": "string"})
    props.setdefault("metadata", {"type": "object", "x-kubernetes-preserve-unknown-fields": True})
    return schema


def strict(schema):
    """定義外のフィールドを拒否する（datree の CRD カタログと同じ変換）。"""
    if isinstance(schema, dict):
        if (
            "properties" in schema
            and "additionalProperties" not in schema
            and not schema.get("x-kubernetes-preserve-unknown-fields")
        ):
            schema["additionalProperties"] = False
        for value in schema.values():
            strict(value)
    elif isinstance(schema, list):
        for value in schema:
            strict(value)
    return schema


for path, source in chart_sources():
    repo, chart, version = source["repoURL"], source["chart"], source["targetRevision"]
    # OCI は `oci://` 付きと無しの両方の書き方があり、repoURL に chart 名まで含むこともある。
    if repo.startswith(("http://", "https://")):
        args = [chart, "--repo", repo]
    else:
        ref = repo.removeprefix("oci://").rstrip("/")
        if not ref.endswith(f"/{chart}"):
            ref = f"{ref}/{chart}"
        args = [f"oci://{ref}"]
    # 必須の values がある chart（external-dns の policy など）は、Application の values を渡さないと描画できない。
    values = (source.get("helm") or {}).get("values") or ""
    rendered = subprocess.run(
        ["helm", "template", "crds", *args, "--version", version, "--include-crds", "-f", "-"],
        input=values, check=True, capture_output=True, text=True,
    ).stdout
    count = 0
    for doc in yaml.load_all(rendered, Loader=Loader):
        if not doc or doc.get("kind") != "CustomResourceDefinition":
            continue
        kind = doc["spec"]["names"]["kind"].lower()
        for crd_version in doc["spec"]["versions"]:
            schema = (crd_version.get("schema") or {}).get("openAPIV3Schema")
            if schema:
                (output / f"{kind}_{crd_version['name']}.json").write_text(json.dumps(strict(ensure_root_fields(schema))))
                count += 1
    print(f"{path.relative_to(root)}: {chart} {version} から {count} 個のスキーマ")
