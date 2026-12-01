#!/usr/bin/env python3
"""Renovate が helmCharts の版を上げた PR のブランチで、同梱の chart を取り直して push する。

Renovate は kustomization.yaml の版だけを書き換えるので、charts/ は古いままになる。
renovate.yml から、検証を起動する前に実行する。
"""

import importlib.util
import json
import os
from pathlib import Path
import subprocess


ROOT = Path(__file__).resolve().parents[3]
BOT = "github-actions[bot]"
BOT_EMAIL = "41898282+github-actions[bot]@users.noreply.github.com"


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), ROOT / f"automation/scripts/ci/{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def git(*args, capture=False):
    result = subprocess.run(["git", "-C", str(ROOT), *args], check=True, text=True, capture_output=capture)
    return result.stdout if capture else None


def owned_renovate_branches(pulls, repo):
    for pr in pulls:
        head = pr["head"]
        if (
            head["ref"].startswith("renovate/")
            and (head.get("repo") or {}).get("full_name") == repo
            and pr["user"]["login"] == BOT
        ):
            yield pr["number"], head["ref"]


def main():
    repo = os.environ["GH_REPO"]
    vendor = load("vendor-helm-charts")
    pages = json.loads(subprocess.check_output(
        ["gh", "api", "--paginate", "--slurp", f"repos/{repo}/pulls?state=open&per_page=100"], text=True,
    ))
    start = git("rev-parse", "HEAD", capture=True).strip()
    try:
        for number, ref in owned_renovate_branches((pr for page in pages for pr in page), repo):
            git("fetch", "--quiet", "origin", ref)
            git("checkout", "--quiet", "--detach", "FETCH_HEAD")
            targets = [(kdir, chart) for kdir, chart in vendor.helm_charts(ROOT) if vendor.problems(kdir, chart)]
            if not targets:
                continue
            for kdir, chart in targets:
                vendor.vendor(kdir, chart)
            git("add", "-A", "manifests")
            # Renovate が自分の commit と見なすよう、Renovate と同じ author にする。
            git("-c", f"user.name={BOT}", "-c", f"user.email={BOT_EMAIL}",
                "commit", "--quiet", "-m", "chore(deps): 同梱の chart を取り直す")
            git("push", "--quiet", "origin", f"HEAD:refs/heads/{ref}")
            print(f"chart を取り直した: PR #{number} ({ref})")
    finally:
        git("checkout", "--quiet", "--detach", start)


if __name__ == "__main__":
    main()
