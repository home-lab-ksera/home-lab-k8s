"""Talos と Kubernetes の目標版が Tuppr の CR から読めることを確認する。"""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]


class VersionTests(unittest.TestCase):
    def read(self, function, **env):
        script = f'source "{ROOT}/automation/scripts/common.sh"; {function}'
        environment = {'PATH': '/usr/bin:/bin', **env}
        return subprocess.run(['bash', '-c', script], env=environment, text=True, capture_output=True)

    def test_reads_versions_from_cr_files(self):
        talos = self.read('read_talos_version')
        kubernetes = self.read('read_kubernetes_version')
        self.assertEqual(talos.returncode, 0, talos.stderr)
        self.assertEqual(kubernetes.returncode, 0, kubernetes.stderr)
        self.assertRegex(talos.stdout.strip(), r'^v\d+\.\d+\.\d+$')
        self.assertRegex(kubernetes.stdout.strip(), r'^v\d+\.\d+\.\d+$')
        self.assertIn(f'version: {talos.stdout.strip()}', (ROOT / 'manifests/platform/tuppr/talos-upgrade.yaml').read_text())
        self.assertIn(f'version: {kubernetes.stdout.strip()}', (ROOT / 'manifests/platform/tuppr/kubernetes-upgrade.yaml').read_text())
        self.assertIn(f'image: ghcr.io/siderolabs/talosctl:{talos.stdout.strip()}', (ROOT / 'manifests/platform/tuppr/talos-upgrade.yaml').read_text())

    def test_kubernetes_minor(self):
        result = self.read('kubernetes_minor v1.38.2')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), '1.38')

    def test_invalid_version_is_an_error(self):
        with tempfile.TemporaryDirectory(prefix='version-test-') as tmp:
            bad = Path(tmp) / 'bad.yaml'
            bad.write_text('spec:\n  talos:\n    version: latest\n')
            result = self.read('read_talos_version', TALOS_UPGRADE_FILE=str(bad))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('読めません', result.stderr)


if __name__ == '__main__':
    unittest.main()
