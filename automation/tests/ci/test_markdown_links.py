import importlib.util
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/ci/check-markdown-links.py"
spec = importlib.util.spec_from_file_location("check_markdown_links", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class MarkdownLinkTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def test_relative_links_files_and_anchors(self):
        self.write("docs/other.md", "# ホストの再起動\n\n## Harbor、RustFS の chart\n\n## 重複\n\n## 重複\n")
        self.write(
            "docs/guide.md",
            "\n".join([
                "[other](other.md#ホストの再起動)",
                "[punctuation](other.md#harborrustfs-の-chart)",
                "[duplicate](other.md#重複-1)",
                "[directory](https://example.com/x)",
                "[file](../README.md)",
                "[code](`missing.md`)",
                "[image](other.md#missing-anchor)",
            ]),
        )
        self.write("README.md", "# readme\n")
        issues = module.check(self.root)
        self.assertEqual(len(issues), 1)
        self.assertIn("missing-anchor", issues[0])

    def test_missing_file_and_anchor_are_reported(self):
        self.write("README.md", "# title\n\n[missing](docs/none.md)\n[bad anchor](#other)\n")
        issues = module.check(self.root)
        self.assertEqual(len(issues), 2)
        self.assertTrue(any("does not exist" in issue for issue in issues))
        self.assertTrue(any("heading anchor" in issue for issue in issues))

    def test_code_blocks_and_inline_code_are_ignored(self):
        self.write(
            "README.md",
            "# title\n\n```md\n[missing](none.md)\n```\n\n`[missing](none.md)`\n",
        )
        self.assertEqual(module.check(self.root), [])

    def test_reference_links_are_checked(self):
        self.write("README.md", "# title\n\n[ref]: missing.md\n")
        issues = module.check(self.root)
        self.assertEqual(len(issues), 1)
        self.assertIn("missing.md", issues[0])


if __name__ == "__main__":
    unittest.main()
