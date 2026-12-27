"""auto-upgrade.sh の判定を、kubectl / talosctl / curl / upgrade-safe を stub にして検証する。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]


class AutoUpgradeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='auto-upgrade-test-')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.trace = self.root / 'trace'
        self.state = self.root / 'state'
        for command in ('bash', 'dirname', 'date', 'awk', 'sed', 'sort', 'tail', 'head',
                        'tr', 'mkdir', 'rm', 'cat', 'grep', 'flock'):
            source = shutil.which(command)
            self.assertIsNotNone(source, command)
            (self.bin / command).symlink_to(source)
        for path in ('automation/scripts/common.sh',
                     'automation/scripts/upgrade/auto-upgrade.sh',
                     'automation/scripts/upgrade/kubernetes-version.sh',
                     'automation/scripts/upgrade/talos-version.sh'):
            target = self.root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / path, target)
        self.fake_script('automation/scripts/run.sh',
                         'echo "run.sh $*" >> "$TRACE"\nexit "${UPGRADE_STATUS:-0}"')
        self.fake_script('automation/scripts/cluster-check.sh',
                         'echo "gate $*" >> "$TRACE"\n'
                         'if [[ "${GATE_STATUS:-0}" != 0 ]]; then echo "argocd/app sync=OutOfSync health=Healthy"; fi\n'
                         'exit "${GATE_STATUS:-0}"')
        self.stub('kubectl', r'''
echo "kubectl $*" >> "$TRACE"
if [[ "${KUBE_STATUS:-0}" != 0 ]]; then exit "$KUBE_STATUS"; fi
case "$*" in
  *"get --raw /version"*) printf '{\n  "major": "1",\n  "gitVersion": "%s",\n  "platform": "linux/amd64"\n}\n' "$SERVER";;
  *"get nodes"*) printf 'k8s-control-plane 192.168.122.10 %s\nk8s-worker2 192.168.122.12 %s\n' "$CP_KUBELET" "$WORKER_KUBELET";;
  *) exit 97;;
esac''')
        self.stub('talosctl', r'''
echo "talosctl $*" >> "$TRACE"
nodes=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "--nodes" ]]; then nodes="$arg"; fi
  prev="$arg"
done
if [[ "$nodes" == "192.168.122.10" ]]; then tag="${TALOS_CP}"; else tag="${TALOS_WORKER}"; fi
printf 'Client:\nTalos v1.15.0\nServer:\n    NODE:       %s\n    Tag:        %s\n' "$nodes" "$tag"''')
        self.stub('curl', '''
echo "curl $*" >> "$TRACE"
case "$*" in
  *hooks.slack*) echo "slack $*" >> "$TRACE";;
  *) exit 98;;
esac''')
        self.env = {
            'PATH': str(self.bin), 'HOME': str(self.root), 'TRACE': str(self.trace),
            'K8S_AUTO_UPGRADE_STATE_DIR': str(self.state), 'LC_ALL': 'C',
            'SERVER': 'v1.36.0', 'CP_KUBELET': 'v1.36.0', 'WORKER_KUBELET': 'v1.36.0',
            'TALOS_CP': 'v1.15.0', 'TALOS_WORKER': 'v1.15.0',
        }
        self.set_desired('v1.36.0')
        self.set_desired_talos('v1.15.0')
        self.write_settings()

    def stub(self, name, body):
        path = self.bin / name
        path.write_text('#!/usr/bin/env bash\nset -euo pipefail\n' + body + '\n')
        path.chmod(0o755)

    def fake_script(self, path, body):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text('#!/usr/bin/env bash\n' + body + '\n')
        target.chmod(0o755)

    def set_desired(self, version):
        (self.root / 'kubernetes-version.txt').write_text(version + '\n')

    def set_desired_talos(self, version):
        (self.root / 'talos-version.txt').write_text(version + '\n')

    def write_settings(self, extra=''):
        (self.root / 'automation/settings.toml').write_text(
            '[auto_upgrade]\nslack_webhook_url = "https://hooks.slack.test/x"\n' + extra)

    def run_auto(self, *args, **env):
        return subprocess.run(
            ['bash', str(self.root / 'automation/scripts/upgrade/auto-upgrade.sh'), *args],
            cwd=self.root, env={**self.env, **env}, text=True, capture_output=True, timeout=15,
        )

    def events(self):
        return self.trace.read_text().splitlines() if self.trace.exists() else []

    def ran_upgrade(self):
        return 'run.sh upgrade-safe' in self.events()

    def slack_messages(self):
        return [e for e in self.events() if e.startswith('slack ')]

    def test_same_version_does_nothing(self):
        result = self.run_auto()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.ran_upgrade())
        self.assertFalse(any(e.startswith('curl') for e in self.events()))

    def test_new_minor_runs_upgrade_and_notifies(self):
        self.set_desired('v1.37.2')
        result = self.run_auto()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        events = self.events()
        self.assertIn('gate ', events)
        self.assertLess(events.index('gate '), events.index('run.sh upgrade-safe'))
        self.assertEqual(len(self.slack_messages()), 2)  # 開始と完了
        self.assertFalse((self.state / 'failed').exists())

    def test_new_talos_patch_runs_upgrade(self):
        self.set_desired_talos('v1.15.1')
        result = self.run_auto()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.ran_upgrade())
        self.assertFalse((self.state / 'failed').exists())

    def test_skipping_a_minor_latches(self):
        self.set_desired('v1.38.0')
        result = self.run_auto()
        self.assertEqual(result.returncode, 1)
        self.assertFalse(self.ran_upgrade())
        self.assertTrue((self.state / 'failed').exists())
        self.assertEqual(len(self.slack_messages()), 1)

    def test_skipping_a_talos_minor_latches(self):
        self.set_desired_talos('v1.17.0')
        result = self.run_auto()
        self.assertEqual(result.returncode, 1)
        self.assertFalse(self.ran_upgrade())
        self.assertIn('minor', (self.state / 'failed').read_text())

    def test_downgrade_latches(self):
        self.set_desired('v1.35.9')
        result = self.run_auto()
        self.assertEqual(result.returncode, 1)
        self.assertFalse(self.ran_upgrade())
        self.assertIn('古い', (self.state / 'failed').read_text())

    def test_talos_downgrade_latches(self):
        self.set_desired_talos('v1.14.9')
        result = self.run_auto()
        self.assertEqual(result.returncode, 1)
        self.assertIn('古い', (self.state / 'failed').read_text())

    def test_mixed_node_versions_latch(self):
        self.set_desired('v1.37.2')
        result = self.run_auto(WORKER_KUBELET='v1.35.0')
        self.assertEqual(result.returncode, 1)
        self.assertFalse(self.ran_upgrade())
        self.assertIn('k8s-worker2', (self.state / 'failed').read_text())

    def test_mixed_talos_versions_latch(self):
        result = self.run_auto(TALOS_WORKER='v1.14.0')
        self.assertEqual(result.returncode, 1)
        self.assertIn('Talos', (self.state / 'failed').read_text())

    def test_failure_latches_and_later_runs_skip_until_cleared(self):
        self.set_desired('v1.36.6')
        first = self.run_auto(UPGRADE_STATUS='1')
        self.assertEqual(first.returncode, 1)
        self.assertTrue((self.state / 'failed').exists())
        self.trace.unlink()
        second = self.run_auto()
        self.assertEqual(second.returncode, 0)
        self.assertEqual(self.events(), [])
        self.assertEqual(self.run_auto('--clear-failure').returncode, 0)
        self.assertFalse((self.state / 'failed').exists())
        third = self.run_auto()
        self.assertEqual(third.returncode, 0, third.stderr)
        self.assertTrue(self.ran_upgrade())

    def test_gate_failure_waits_and_notifies_once_per_version(self):
        self.set_desired('v1.37.2')
        for _ in range(2):
            result = self.run_auto(GATE_STATUS='1')
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.ran_upgrade())
        self.assertFalse((self.state / 'failed').exists())
        self.assertEqual(len(self.slack_messages()), 1)

    def test_unreachable_cluster_is_retried_later(self):
        self.set_desired('v1.37.2')
        result = self.run_auto(KUBE_STATUS='255')
        self.assertEqual(result.returncode, 0)
        self.assertFalse((self.state / 'failed').exists())
        self.assertEqual(self.slack_messages(), [])

    def test_dry_run_neither_upgrades_nor_notifies(self):
        self.set_desired('v1.37.2')
        result = self.run_auto('--dry-run')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('dry-run', result.stdout + result.stderr)
        self.assertFalse(self.ran_upgrade())
        self.assertFalse(any(e.startswith('gate') for e in self.events()))
        self.assertEqual(self.slack_messages(), [])

    def test_invalid_version_file_latches(self):
        self.set_desired('1.37')
        result = self.run_auto()
        self.assertEqual(result.returncode, 1)
        self.assertTrue((self.state / 'failed').exists())

    def test_invalid_talos_version_file_latches(self):
        self.set_desired_talos('1.15')
        result = self.run_auto()
        self.assertEqual(result.returncode, 1)
        self.assertTrue((self.state / 'failed').exists())


class VersionFileTests(unittest.TestCase):
    def test_repository_version_files_are_valid(self):
        self.assertRegex((ROOT / 'kubernetes-version.txt').read_text(), r'^v\d+\.\d+\.\d+\n$')
        self.assertRegex((ROOT / 'talos-version.txt').read_text(), r'^v\d+\.\d+\.\d+\n$')


if __name__ == '__main__':
    unittest.main()
