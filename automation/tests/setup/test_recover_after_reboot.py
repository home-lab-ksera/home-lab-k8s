"""recover-after-reboot.sh の VM 起動を、virsh / kubectl を stub にして検証する。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / 'automation/scripts/recover-after-reboot.sh'


class RecoverAfterRebootTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='recover-test-')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        for command in ('bash', 'awk', 'tr', 'dirname', 'touch'):
            source = shutil.which(command)
            self.assertIsNotNone(source, command)
            (self.bin / command).symlink_to(source)
        self.stub('sleep', 'exit 0')
        self.stub('kubectl', 'printf "k8s-control-plane Ready control-plane 1d v1\\nk8s-worker2 Ready worker 1d v1\\n"')

    def stub(self, name, body):
        path = self.bin / name
        path.write_text('#!/usr/bin/env bash\n' + body + '\n')
        path.chmod(0o755)

    def run_script(self):
        environment = {
            'PATH': str(self.bin), 'HOME': str(self.root), 'STATE_DIR': str(self.root),
            'K8S_SETTINGS_FILE': '/nonexistent', 'RECOVER_MAX_WAIT_SECONDS': '0',
        }
        return subprocess.run(['bash', str(SCRIPT)], env=environment, text=True, capture_output=True)

    def virsh(self, start_succeeds, state_after_start):
        # 最初の domstate は shut off。start の後の domstate は state_after_start を返す。
        self.stub('virsh', f'''
case "$1" in
  list) [[ "$*" == *--name* ]] && echo k8s-control-plane-x || echo "1 k8s-control-plane-x running";;
  domstate)
    # systemd から動くと LANG=ja_JP.UTF-8 になる。C 以外のロケールでは日本語で返す。
    state="shut off"
    [[ -f "$STATE_DIR/started" ]] && state="{state_after_start}"
    if [[ "${{LC_ALL:-}}" == C ]]; then echo "$state"; else [[ "$state" == running ]] && echo "実行中" || echo "停止"; fi;;
  start) touch "$STATE_DIR/started"; {'exit 0' if start_succeeds else 'echo "error: ドメインはすでに起動中です" >&2; exit 1'};;
esac''')

    def test_autostart_race_is_not_a_failure(self):
        # 状態を見た直後に libvirt の autostart が起動し、start が「すでに起動中」で失敗する。
        self.virsh(start_succeeds=False, state_after_start='running')
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('autostart で起動済み: k8s-control-plane-x', result.stdout)

    def test_start_failure_without_running_fails(self):
        self.virsh(start_succeeds=False, state_after_start='shut off')
        result = self.run_script()
        self.assertEqual(result.returncode, 1)
        self.assertIn('起動できません', result.stderr)


if __name__ == '__main__':
    unittest.main()
