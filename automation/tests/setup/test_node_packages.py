"""node-packages.sh（upgrade.sh がノードで実行する）を、apt と systemctl を stub にして検証する。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / 'automation/scripts/upgrade/node-packages.sh'


class NodePackagesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='node-packages-test-')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.trace = self.root / 'trace'
        for command in ('bash', 'awk', 'cat', 'seq'):
            (self.bin / command).symlink_to(shutil.which(command))
        for name in ('apt-get', 'apt-mark', 'systemctl'):
            self.stub(name, f'echo "{name} $*" >> "$TRACE"')
        # 実機の madison は新しい版から並ぶ。パイプのバッファ（64KiB）を超える量を出し、
        # 読み手が途中で終わると SIGPIPE になる状況を再現する。
        self.stub('apt-cache', r'''
for v in 1.36.6 1.36.5 1.36.0; do echo " kubeadm | ${v}-1.1 | https://pkgs.k8s.io/core:/stable:/v1.36/deb  Packages"; done
for i in $(seq 1 5000); do echo " kubeadm | 1.35.${i}-1.1 | https://pkgs.k8s.io/core:/stable:/v1.35/deb  Packages"; done''')

    def stub(self, name, body):
        path = self.bin / name
        path.write_text('#!/usr/bin/env bash\n' + body + '\n')
        path.chmod(0o755)

    def run_script(self, *args):
        result = subprocess.run(
            ['bash', str(SCRIPT), *args], text=True, capture_output=True, timeout=30,
            env={'PATH': str(self.bin), 'TRACE': str(self.trace), 'APT_SOURCES_DIR': str(self.root)},
        )
        events = self.trace.read_text().splitlines() if self.trace.exists() else []
        return result, events

    def test_installs_exact_version_with_cri_tools_and_holds(self):
        result, events = self.run_script('1.36.6', '1.36', 'kubeadm')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('apt-get install -y --allow-change-held-packages kubeadm=1.36.6-1.1 cri-tools', events)
        self.assertIn('apt-mark hold kubeadm', events)
        self.assertIn('apt-mark manual cri-tools', events)
        self.assertNotIn('systemctl restart kubelet', events)
        self.assertIn('/core:/stable:/v1.36/deb/', (self.root / 'kubernetes.list').read_text())

        result, events = self.run_script('1.36.6', '1.36', 'kubelet', 'kubectl')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('apt-get install -y --allow-change-held-packages kubelet=1.36.6-1.1 kubectl=1.36.6-1.1', events)
        self.assertIn('systemctl restart kubelet', events)

    def test_missing_version_installs_nothing(self):
        result, events = self.run_script('1.37.0', '1.37', 'kubeadm')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('1.37.0', result.stderr)
        self.assertFalse(any(e.startswith(('apt-get install', 'apt-mark')) for e in events))


if __name__ == '__main__':
    unittest.main()
