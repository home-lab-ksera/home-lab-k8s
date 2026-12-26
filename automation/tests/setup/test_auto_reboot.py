"""auto-reboot.sh の判定を、kubectl / systemctl / curl などを stub にして検証する。"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / 'automation/scripts/host/auto-reboot.sh'


class AutoRebootTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='auto-reboot-test-')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.trace = self.root / 'trace'
        self.trace.write_text('')
        for command in ('bash', 'dirname', 'date', 'awk', 'sed', 'sort', 'tr', 'mkdir', 'rm', 'cat', 'grep', 'env'):
            source = shutil.which(command)
            self.assertIsNotNone(source, command)
            (self.bin / command).symlink_to(source)
        self.stub('systemctl', '''
echo "systemctl $*" >> "$TRACE"
if [[ "$1" == is-active ]]; then exit "${UPGRADE_ACTIVE:-1}"; fi''')
        self.stub('curl', 'echo "curl" >> "$TRACE"')
        self.stub('sleep', 'echo "sleep $*" >> "$TRACE"')
        self.stub('kubectl', '''
echo "kubectl $*" >> "$TRACE"
if [[ "${KUBE_STATUS:-0}" != 0 ]]; then exit "$KUBE_STATUS"; fi
case "$*" in
  "get nodes"*) printf 'k8s-control-plane Ready\\nk8s-worker2 Ready\\n';;
  *"get jobs"*) printf '%b' "${JOBS:-}";;
  *"get applications"*) printf 'core Healthy\\n';;
esac''')
        self.reboot_required = self.root / 'reboot-required'

    def stub(self, name, body):
        path = self.bin / name
        path.write_text('#!/usr/bin/env bash\n' + body + '\n')
        path.chmod(0o755)

    def run_script(self, *args, **env):
        environment = {
            'PATH': str(self.bin), 'TRACE': str(self.trace), 'HOME': str(self.root),
            'K8S_AUTO_REBOOT_ENV': '/nonexistent', 'REBOOT_REQUIRED_FILE': str(self.reboot_required),
            'K8S_AUTO_REBOOT_STATE_DIR': str(self.root / 'state'), 'SLACK_WEBHOOK_URL': 'https://hooks.slack.com/services/x',
            'JOB_WAIT_SECONDS': '0',
        }
        environment.update(env)
        result = subprocess.run(['bash', str(SCRIPT), *args], env=environment, text=True, capture_output=True)
        return result, self.trace.read_text()

    def test_nothing_to_do_without_reboot_required(self):
        result, trace = self.run_script()
        self.assertEqual(result.returncode, 0)
        self.assertIn('再起動は要りません', result.stdout)
        self.assertEqual(trace, '')

    def test_reboots_when_only_standalone_jobs_are_running(self):
        self.reboot_required.write_text('*** System restart required ***\n')
        (self.root / 'reboot-required.pkgs').write_text('linux-base\nlinux-image\nlinux-base\n')
        # 単独の Job（CronJob から作られていない再試行 Job など）は待たない。終わった CronJob の Job も待たない。
        jobs = 'sandbox retry-job 1 <none>\\nsandbox hitomi-monitor-1 <none> CronJob\\n'
        result, trace = self.run_script(JOBS=jobs)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('systemctl reboot', trace)
        self.assertIn('curl', trace)
        self.assertIn('linux-base linux-image', result.stdout)
        self.assertTrue((self.root / 'state/rebooted-at').exists())

    def test_running_cronjob_job_postpones(self):
        self.reboot_required.write_text('')
        result, trace = self.run_script(JOBS='sandbox hitomi-monitor-1 1 CronJob\\n')
        self.assertEqual(result.returncode, 0)
        self.assertIn('Job が終わらない', result.stdout)
        self.assertIn('sandbox/hitomi-monitor-1', result.stdout)
        self.assertNotIn('systemctl reboot', trace)

    def test_kubernetes_upgrade_or_unreachable_api_postpones(self):
        self.reboot_required.write_text('')
        result, trace = self.run_script(UPGRADE_ACTIVE='0')
        self.assertEqual(result.returncode, 0)
        self.assertIn('自動更新が動いている', result.stdout)
        self.assertNotIn('systemctl reboot', trace)

        result, trace = self.run_script(KUBE_STATUS='1')
        self.assertEqual(result.returncode, 1)
        self.assertIn('API に届かない', result.stdout)
        self.assertNotIn('systemctl reboot', trace)

    def test_postponed_notification_is_sent_once_per_reboot_required(self):
        self.reboot_required.write_text('')
        result, trace = self.run_script(JOBS='sandbox hitomi-monitor-1 1 CronJob\\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('curl', trace)
        self.trace.write_text('')
        result, trace = self.run_script(JOBS='sandbox hitomi-monitor-1 1 CronJob\\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('見送りの通知は送信済み', result.stdout)
        self.assertNotIn('curl', trace)

    def test_dry_run_neither_notifies_nor_reboots(self):
        self.reboot_required.write_text('')
        result, trace = self.run_script('--dry-run')
        self.assertEqual(result.returncode, 0)
        self.assertIn('[dry-run] ホストを再起動します', result.stdout)
        self.assertNotIn('systemctl reboot', trace)
        self.assertNotIn('curl', trace)
        self.assertFalse((self.root / 'state').exists())


if __name__ == '__main__':
    unittest.main()
