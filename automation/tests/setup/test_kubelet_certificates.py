"""kubelet の serving 証明書の確認が、承認をせず、control-plane での検証の結果をそのまま返すことを確かめる。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / 'automation/scripts/kubelet-serving-certificates.sh'


class CertificateCheckTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        for command in ('bash', 'dirname', 'cat'):
            (self.bin / command).symlink_to(shutil.which(command))
        # ssh は、渡された remote の本文を記録して、指定の終了コードで返す。
        (self.bin / 'ssh').write_text('#!/usr/bin/env bash\necho "${!#}" > "$ROOT/command"\ncat > "$ROOT/body"\nexit "${SSH_STATUS:-0}"\n')
        (self.bin / 'ssh').chmod(0o755)

    def run_check(self, *args, **env):
        return subprocess.run(['bash', str(SCRIPT), *args], env={
            'PATH': str(self.bin), 'ROOT': str(self.root), **env,
        }, text=True, capture_output=True, timeout=10)

    def test_checks_with_cluster_ca_and_never_approves(self):
        result = self.run_check(KUBELET_CERT_WAIT_SECONDS='60')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / 'command').read_text().strip(), 'WAIT_SECONDS=60 bash -s')
        body = (self.root / 'body').read_text()
        self.assertIn('-CAfile /etc/kubernetes/pki/ca.crt', body)
        self.assertIn('-verify_ip "$ip" -verify_return_error', body)
        self.assertNotIn('certificate approve', body)

    def test_failure_propagates_and_bad_input_is_rejected(self):
        self.assertNotEqual(self.run_check('--prepare').returncode, 0)
        self.assertNotEqual(self.run_check(KUBELET_CERT_WAIT_SECONDS='1; rm -rf /').returncode, 0)
        self.assertFalse((self.root / 'command').exists())
        self.assertEqual(self.run_check(SSH_STATUS='42').returncode, 42)


if __name__ == '__main__':
    unittest.main()
