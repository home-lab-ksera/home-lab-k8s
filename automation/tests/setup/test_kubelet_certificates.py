"""kubelet の serving 証明書の確認が、承認をせず、クラスタ CA で検証することを確かめる。"""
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
        self.trace = self.root / 'trace'
        for command in ('bash', 'dirname', 'cat', 'base64', 'mktemp', 'rm', 'sleep', 'date'):
            source = shutil.which(command)
            self.assertIsNotNone(source, command)
            (self.bin / command).symlink_to(source)
        (self.bin / 'kubectl').write_text('''#!/usr/bin/env bash
echo "kubectl $*" >> "$TRACE"
case "$*" in
  "config view"*) printf "ZmFrZS1jYQo=";;
  *"get nodes"*) printf "k8s-control-plane 192.168.122.10\\nk8s-worker2 192.168.122.12\\n";;
esac
''')
        (self.bin / 'kubectl').chmod(0o755)
        (self.bin / 'openssl').write_text('''#!/usr/bin/env bash
echo "openssl $*" >> "$TRACE"
if [[ "${OPENSSL_STATUS:-0}" != 0 ]]; then exit "$OPENSSL_STATUS"; fi
if [[ "$1" == x509 ]]; then echo CERT; fi
''')
        (self.bin / 'openssl').chmod(0o755)

    def run_check(self, *args, **env):
        return subprocess.run(['bash', str(SCRIPT), *args], env={
            'PATH': str(self.bin), 'HOME': str(self.root), 'TRACE': str(self.trace),
            'KUBECONFIG': str(self.root / 'kubeconfig'), **env,
        }, text=True, capture_output=True, timeout=10)

    def test_checks_with_cluster_ca_and_never_approves(self):
        result = self.run_check(KUBELET_CERT_WAIT_SECONDS='60')
        self.assertEqual(result.returncode, 0, result.stderr)
        trace = self.trace.read_text()
        self.assertIn('-verify_ip 192.168.122.10 -verify_return_error', trace)
        self.assertIn('-CAfile', trace)
        self.assertNotIn('certificate approve', trace)

    def test_failure_propagates_and_bad_input_is_rejected(self):
        self.assertNotEqual(self.run_check('--prepare').returncode, 0)
        self.assertNotEqual(self.run_check(KUBELET_CERT_WAIT_SECONDS='1; rm -rf /').returncode, 0)
        self.assertFalse(self.trace.exists())
        result = self.run_check(KUBELET_CERT_WAIT_SECONDS='0', OPENSSL_STATUS='42')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('certificate approve', self.trace.read_text())


if __name__ == '__main__':
    unittest.main()
