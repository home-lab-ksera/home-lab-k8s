"""API サーバーの暗号化・監査の準備（prepare.sh）と、kubeadm の設定の対応を確かめる。"""
import base64
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[3]
DIR = ROOT / 'automation/infrastructure/apiserver-security'


class PrepareTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.security = self.root / 'security'
        self.audit = self.root / 'audit'

    def prepare(self):
        return subprocess.run(['bash', str(DIR / 'prepare.sh'), str(DIR / 'audit-policy.yaml')], env={
            'PATH': '/usr/bin:/bin', 'SECURITY_DIR': str(self.security), 'AUDIT_DIR': str(self.audit),
        }, text=True, capture_output=True)

    def test_creates_key_once_and_keeps_it(self):
        self.assertEqual(self.prepare().returncode, 0)
        keyfile = self.security / 'encryption-config.yaml'
        config = yaml.safe_load(keyfile.read_text())
        key = config['resources'][0]['providers'][0]['aescbc']['keys'][0]['secret']
        self.assertEqual(len(base64.b64decode(key)), 32)
        self.assertEqual(config['resources'][0]['providers'][1], {'identity': {}})
        self.assertEqual(oct(keyfile.stat().st_mode & 0o777), '0o600')
        self.assertEqual(oct(self.security.stat().st_mode & 0o777), '0o700')
        before = keyfile.read_text()
        self.assertEqual(self.prepare().returncode, 0)
        self.assertEqual(keyfile.read_text(), before)
        self.assertEqual((self.security / 'audit-policy.yaml').read_text(), (DIR / 'audit-policy.yaml').read_text())

    def test_broken_key_is_not_replaced(self):
        self.security.mkdir()
        (self.security / 'encryption-config.yaml').write_text('broken\n')
        result = self.prepare()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.security / 'encryption-config.yaml').read_text(), 'broken\n')


class KubeadmConfigTests(unittest.TestCase):
    def test_policy_is_valid_and_kubeadm_points_at_prepared_files(self):
        policy = yaml.safe_load((DIR / 'audit-policy.yaml').read_text())
        self.assertEqual(policy['kind'], 'Policy')
        self.assertEqual(policy['rules'][-1], {'level': 'Metadata'})
        main_tf = (ROOT / 'automation/infrastructure/main.tf').read_text()
        for path in ('/etc/kubernetes/security/encryption-config.yaml', '/etc/kubernetes/security/audit-policy.yaml',
                     '/var/log/kubernetes/audit/audit.log'):
            self.assertIn(path, main_tf)
        self.assertRegex(main_tf, re.compile(r'prepare\.sh /tmp/apiserver-security/audit-policy\.yaml'))
        self.assertNotIn('configure.py', main_tf)


if __name__ == '__main__':
    unittest.main()
