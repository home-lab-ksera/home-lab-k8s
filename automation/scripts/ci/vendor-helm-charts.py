#!/usr/bin/env python3
"""kustomization.yaml の helmCharts と、同梱した charts/<name>-<version>/ を揃える。

ArgoCD は同期のときに chart を取りに行かないよう、chart を同梱している。
引数なしでは足りない chart を helm pull し、古い版のディレクトリを消す。
--check では食い違いを報告して失敗するだけで、何も書き換えない。
"""

import argparse
from pathlib import Path
import shutil
import subprocess
import sys

import yaml


ROOT = Path(__file__).resolve().parents[3]


def helm_charts(root):
    """(kustomization のディレクトリ, helmCharts の要素) を返す。"""
    for kfile in sorted((root / "manifests").rglob("kustomization.yaml")):
        if "/charts/" in kfile.as_posix():
            continue
        doc = yaml.safe_load(kfile.read_text()) or {}
        for chart in doc.get("helmCharts") or []:
            if chart.get("repo") and chart.get("version"):
                yield kfile.parent, chart


def problems(kdir, chart):
    """期待する版のディレクトリがない、または古い版が残っていれば、その内容を返す。"""
    name, version = chart["name"], str(chart["version"])
    charts = kdir / "charts"
    want = charts / f"{name}-{version}"
    found = []
    chart_yaml = want / name / "Chart.yaml"
    if not chart_yaml.is_file():
        found.append(f"{want.relative_to(ROOT)} がない")
    elif str((yaml.safe_load(chart_yaml.read_text()) or {}).get("version")) != version:
        found.append(f"{chart_yaml.relative_to(ROOT)} の版が {version} でない")
    stale = [p for p in charts.glob(f"{name}-*") if p.is_dir() and p != want]
    found += [f"{p.relative_to(ROOT)} が残っている" for p in sorted(stale)]
    return found


def vendor(kdir, chart):
    name, version = chart["name"], str(chart["version"])
    charts = kdir / "charts"
    for old in charts.glob(f"{name}-*"):
        if old.is_dir():
            shutil.rmtree(old)
    subprocess.run(
        ["helm", "pull", name, "--repo", chart["repo"], "--version", version,
         "--untar", "--untardir", str(charts / f"{name}-{version}")],
        check=True,
    )
    # helm は展開先に <name>-<version>.tgz という作業用の残りを置くことがある。chart 以外は消す。
    for extra in (charts / f"{name}-{version}").iterdir():
        if extra.name != name:
            shutil.rmtree(extra) if extra.is_dir() else extra.unlink()
    print(f"取得: {(charts / f'{name}-{version}').relative_to(ROOT)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="食い違いを報告するだけ")
    args = parser.parse_args()

    failed = False
    for kdir, chart in helm_charts(ROOT):
        found = problems(kdir, chart)
        if not found:
            continue
        if args.check:
            failed = True
            for message in found:
                print(f"ERROR: {message}（automation/scripts/ci/vendor-helm-charts.py で取り直す）", file=sys.stderr)
        else:
            vendor(kdir, chart)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
