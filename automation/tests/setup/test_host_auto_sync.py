"""sync-host-auto.sh の確認（git / systemctl を stub にして検証する）。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / 'automation/host-setup/sync-host-auto.sh'
UNITS = [
    'k8s-auto-upgrade.service',
    'k8s-auto-upgrade.timer',
    'k8s-auto-reboot.service',
    'k8s-auto-reboot.timer',
    'k8s-auto-reboot-check.service',
]


class HostAutoSyncTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='host-auto-sync-test-')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.trace = self.root / 'trace'
        self.trace.write_text('')
        for command in ('bash', 'cmp', 'install'):
            source = shutil.which(command)
            self.assertIsNotNone(source, command)
            (self.bin / command).symlink_to(source)
        self.stub('git', 'echo "git $*" >> "$TRACE"')
        self.stub('systemctl', 'echo "systemctl $*" >> "$TRACE"')
        self.repo = self.root / 'repo'
        self.units = self.root / 'units'
        self.units.mkdir()
        (self.repo / '.git').mkdir(parents=True)
        source_units = self.repo / 'automation/host-setup/systemd'
        source_units.mkdir(parents=True)
        for name in UNITS:
            (source_units / name).write_text(f'unit {name}\n')

    def stub(self, name, body):
        path = self.bin / name
        path.write_text('#!/usr/bin/env bash\n' + body + '\n')
        path.chmod(0o755)

    def run_script(self):
        environment = {
            'PATH': f'{self.bin}:/usr/bin:/bin', 'TRACE': str(self.trace),
            'HOST_AUTO_REPO_DIR': str(self.repo), 'UNIT_DIR': str(self.units),
        }
        result = subprocess.run(['bash', str(SCRIPT)], env=environment, text=True, capture_output=True)
        return result, self.trace.read_text()

    def test_updates_clone_and_installs_changed_units(self):
        result, trace = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'git -C {self.repo} fetch --quiet origin main', trace)
        self.assertIn(f'git -C {self.repo} reset --quiet --hard origin/main', trace)
        self.assertIn('systemctl daemon-reload', trace)
        self.assertIn('systemctl enable --quiet', trace)
        self.assertIn('systemctl start --quiet', trace)
        for name in UNITS:
            self.assertEqual((self.units / name).read_text(), f'unit {name}\n')

        self.trace.write_text('')
        result, trace = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('systemctl', trace)

        (self.repo / 'automation/host-setup/systemd/k8s-auto-upgrade.timer').write_text('changed\n')
        self.trace.write_text('')
        result, trace = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('systemctl daemon-reload', trace)
        self.assertEqual((self.units / 'k8s-auto-upgrade.timer').read_text(), 'changed\n')

    def test_units_use_root_owned_clone(self):
        for name in UNITS:
            text = (ROOT / 'automation/host-setup/systemd' / name).read_text()
            self.assertNotIn('/usr/local/lib/k8s-auto-reboot', text, name)
            self.assertNotIn('@USER@', text, name)
            self.assertNotIn('@REPO@', text, name)
            if name.endswith('.service'):
                self.assertIn('/opt/home-lab-k8s-auto/', text, name)


if __name__ == '__main__':
    unittest.main()
