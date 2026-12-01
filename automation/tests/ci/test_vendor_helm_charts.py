"""同梱 chart の版の食い違いの検出と、取り直す PR の選び方を検証する。"""

import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[3]


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), ROOT / f"automation/scripts/ci/{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


vendor = load("vendor-helm-charts")
renovate = load("vendor-renovate-charts")


class ProblemsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.kdir = self.root / "manifests/platform/harbor"
        self.kdir.mkdir(parents=True)
        (self.kdir / "kustomization.yaml").write_text(
            "helmCharts:\n  - name: harbor\n    repo: https://helm.goharbor.io\n    version: 1.2.3\n"
        )
        patcher = patch.object(vendor, "ROOT", self.root)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(self.tmp.cleanup)

    def chart(self, version, chart_version=None):
        path = self.kdir / f"charts/harbor-{version}/harbor"
        path.mkdir(parents=True)
        (path / "Chart.yaml").write_text(f"name: harbor\nversion: {chart_version or version}\n")

    def charts(self):
        return list(vendor.helm_charts(self.root))

    def test_matching_chart_is_ok(self):
        self.chart("1.2.3")
        [(kdir, chart)] = self.charts()
        self.assertEqual(vendor.problems(kdir, chart), [])

    def test_missing_wrong_and_stale_charts_are_reported(self):
        self.chart("1.2.2")
        [(kdir, chart)] = self.charts()
        found = vendor.problems(kdir, chart)
        self.assertEqual(len(found), 2)
        self.assertIn("harbor-1.2.3 がない", found[0])
        self.assertIn("harbor-1.2.2 が残っている", found[1])

        self.chart("1.2.3", chart_version="9.9.9")
        self.assertIn("の版が 1.2.3 でない", vendor.problems(kdir, chart)[0])

    def test_vendored_chart_contents_are_not_scanned(self):
        self.chart("1.2.3")
        nested = self.kdir / "charts/harbor-1.2.3/harbor/kustomization.yaml"
        nested.write_text("helmCharts:\n  - name: other\n    repo: https://example\n    version: 1\n")
        self.assertEqual([chart["name"] for _, chart in self.charts()], ["harbor"])


class BranchTests(unittest.TestCase):
    def test_only_owned_renovate_branches(self):
        def pr(number, repo="owner/repo", user="github-actions[bot]", ref="renovate/harbor"):
            return {"number": number, "user": {"login": user}, "head": {"ref": ref, "repo": {"full_name": repo}}}

        pulls = [pr(1), pr(2, repo="fork/repo"), pr(3, user="other"), pr(4, ref="feature/x")]
        self.assertEqual(list(renovate.owned_renovate_branches(pulls, "owner/repo")), [(1, "renovate/harbor")])


if __name__ == "__main__":
    unittest.main()
