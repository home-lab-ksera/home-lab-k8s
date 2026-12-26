"""ホストの設定（NFS の export 先、node_exporter、自動更新）がリポジトリのスクリプトに入っているか確かめる。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[3]
SETUP_HOST = ROOT / 'automation/host-setup/setup-host.sh'
SETUP_STORAGE = ROOT / 'automation/host-setup/setup-storage.sh'


class HostSettingsTests(unittest.TestCase):
    def test_nfs_export_is_limited_to_vm_network(self):
        text = SETUP_STORAGE.read_text()
        self.assertIn('192.168.122.0/24(rw,sync,no_subtree_check,no_root_squash)', text)
        self.assertNotIn('nfs-share *(', text)

    def test_node_exporter_collects_mnt_and_timers(self):
        text = SETUP_HOST.read_text()
        self.assertIn('--collector.filesystem.mount-points-exclude=^/(dev|proc|run|sys|media|var/lib/docker/.+|var/lib/containers/storage/.+)($|/)', text)
        self.assertIn('prometheus-node-exporter-collectors', text)
        self.assertIn('prometheus-node-exporter-apt.timer', text)
        self.assertIn('prometheus-node-exporter-nvme.timer', text)
        self.assertIn('prometheus-node-exporter-smartmon.timer', text)

    def test_unattended_upgrades_ufw_and_tailscale_are_configured(self):
        text = SETUP_HOST.read_text()
        self.assertIn('APT::Periodic::Unattended-Upgrade "1";', text)
        self.assertIn('ufw allow from 192.168.122.0/24 to any port 9100 proto tcp', text)
        self.assertIn('add_apt_repo tailscale', text)
        self.assertIn('tailscale up --accept-routes=false', text)


if __name__ == '__main__':
    unittest.main()
