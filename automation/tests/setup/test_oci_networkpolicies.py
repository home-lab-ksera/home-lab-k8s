"""OCI の k3s の sandbox の許可（manifests/oci/core）。判定は自宅のテストと同じ関数を使う。"""
from pathlib import Path
import unittest

import yaml

import test_workload_networkpolicies as home

ROOT = Path(__file__).resolve().parents[3]
OCI_POLICIES = [doc for doc in yaml.safe_load_all((ROOT / 'manifests/oci/core/sandbox-networkpolicies.yaml').read_text())
                if doc and doc['kind'] == 'NetworkPolicy']
OCI_POLICIES.extend(home.clusterwide_policies())
GATEWAY = {'app.kubernetes.io/name': 'nginx-gateway-nginx'}
PUBLIC = {'app.kubernetes.io/name': 'public-nginx'}
HOME_POSTGRESQL = '100.101.144.118'
HOME_API_HUB = '100.80.107.77'


def allowed(*args):
    saved = home.POLICIES
    home.POLICIES = OCI_POLICIES
    try:
        return home.allowed(*args)
    finally:
        home.POLICIES = saved


class OciNetworkPolicyTests(unittest.TestCase):
    def test_only_internet_gateway_reaches_blog_not_rsshub(self):
        self.assertTrue(allowed('sandbox', {'app': 'blog'}, 'Ingress', 'nginx-gateway', PUBLIC, '10.42.0.5', 80))
        self.assertFalse(allowed('sandbox', {'app': 'rsshub'}, 'Ingress', 'nginx-gateway', PUBLIC, '10.42.0.5', 1200))
        self.assertTrue(allowed('sandbox', {'app': 'rsshub'}, 'Ingress', 'nginx-gateway', GATEWAY, '10.42.0.6', 1200))

    def test_home_services_only_for_their_clients(self):
        db_client = {'app': 'hitomi-metrics', 'database.k8s-myhome.local/shared-postgresql': 'true'}
        self.assertTrue(allowed('sandbox', db_client, 'Egress', '', {}, HOME_POSTGRESQL, 5432))
        self.assertFalse(allowed('sandbox', {'app': 'rsshub'}, 'Egress', '', {}, HOME_POSTGRESQL, 5432))
        self.assertTrue(allowed('sandbox', {'app': 'market-collector'}, 'Egress', '', {}, HOME_API_HUB, 3000))
        self.assertFalse(allowed('sandbox', {'app': 'blog'}, 'Egress', '', {}, HOME_API_HUB, 3000))

    def test_web_egress_does_not_open_private_networks(self):
        self.assertTrue(allowed('sandbox', {'app': 'hitomi-monitor'}, 'Egress', '', {}, '1.1.1.1', 443))
        for address in ['10.20.1.86', '192.168.122.100', HOME_POSTGRESQL]:
            self.assertFalse(allowed('sandbox', {'app': 'rsshub'}, 'Egress', '', {}, address, 443))
        self.assertFalse(allowed('sandbox', {'app': 'blog'}, 'Egress', '', {}, '1.1.1.1', 443))

    def test_cache_and_metrics(self):
        self.assertTrue(allowed('sandbox', {'app': 'rsshub-redis'}, 'Ingress', 'sandbox', {'app': 'rsshub'}, '10.42.0.7', 6379))
        self.assertFalse(allowed('sandbox', {'app': 'rsshub-redis'}, 'Ingress', 'sandbox', {'app': 'blog'}, '10.42.0.7', 6379))
        self.assertTrue(allowed('sandbox', {'app': 'hitomi-metrics'}, 'Egress', 'observability',
                                {'app.kubernetes.io/name': 'victoria-metrics'}, '10.42.0.8', 8428))
        self.assertFalse(allowed('sandbox', {'app': 'hitomi-monitor'}, 'Egress', 'observability',
                                 {'app.kubernetes.io/name': 'victoria-metrics'}, '10.42.0.8', 8428))


if __name__ == '__main__':
    unittest.main()
