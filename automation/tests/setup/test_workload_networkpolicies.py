"""重要な許可／拒否経路を、全ポリシーの和集合で回帰検証する。"""
import ipaddress
from pathlib import Path
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[3]


def clusterwide_policies(path=None):
    """CiliumClusterwideNetworkPolicy を、テストで判定する NetworkPolicy の形に直す。"""
    path = path or ROOT / 'manifests/core/shared/clusterwide-networkpolicies.yaml'
    policies = []
    for doc in yaml.safe_load_all(Path(path).read_text()):
        if not doc or doc['kind'] != 'CiliumClusterwideNetworkPolicy':
            continue
        spec = doc['spec']
        namespaces = [value for expr in spec['endpointSelector'].get('matchExpressions', [])
                      if expr['key'] == 'k8s:io.kubernetes.pod.namespace' and expr['operator'] == 'In'
                      for value in expr['values']]
        default_deny = spec.get('enableDefaultDeny') or {}
        policy_types = [direction for direction in ('Ingress', 'Egress') if default_deny.get(direction.lower())]
        for namespace in namespaces:
            meta = {'namespace': namespace, 'name': doc['metadata']['name']}
            if policy_types:
                policies.append({'kind': 'NetworkPolicy', 'metadata': meta,
                                 'spec': {'podSelector': {}, 'policyTypes': policy_types, 'ingress': [], 'egress': []}})
            egress = []
            for rule in spec.get('egress') or []:
                ports = []
                for to_port in rule.get('toPorts', []):
                    for port in to_port.get('ports', []):
                        protocols = ['TCP', 'UDP'] if port.get('protocol', 'TCP') == 'ANY' else [port.get('protocol', 'TCP')]
                        ports.extend({'protocol': protocol, 'port': int(port['port'])} for protocol in protocols)
                for endpoint in rule.get('toEndpoints', []):
                    labels = endpoint.get('matchLabels', {})
                    peer_ns = labels.get('k8s:io.kubernetes.pod.namespace')
                    peer_pod = {key.removeprefix('k8s:'): value for key, value in labels.items()
                                if key != 'k8s:io.kubernetes.pod.namespace'}
                    egress.append({'to': [{'namespaceSelector': {'matchLabels': {'kubernetes.io/metadata.name': peer_ns}},
                                           'podSelector': {'matchLabels': peer_pod}}], 'ports': ports})
            if egress:
                policies.append({'kind': 'NetworkPolicy', 'metadata': meta,
                                 'spec': {'podSelector': {}, 'policyTypes': ['Egress'], 'egress': egress}})
    return policies


POLICIES = list(yaml.safe_load_all((ROOT / 'manifests/core/workload-networkpolicies.yaml').read_text()))
POLICIES.extend(clusterwide_policies())
for policy_file in ['manifests/core/application-networkpolicies.yaml',
                    'manifests/core/networkpolicies.yaml',
                    'manifests/platform/shared-postgresql/application-networkpolicy.yaml',
                    'manifests/platform/shared-postgresql/postgresql.yaml']:
    POLICIES.extend(doc for doc in yaml.safe_load_all((ROOT / policy_file).read_text())
                    if doc and doc['kind'] == 'NetworkPolicy')


def matches(selector, labels):
    return all(labels.get(k) == v for k, v in selector.get('matchLabels', {}).items()) and all(
        labels.get(expr['key']) in expr['values'] for expr in selector.get('matchExpressions', []))


def port_matches(rule, port, protocol):
    # ports を省略した rule は全 port・全 protocol を許可する。
    if 'ports' not in rule:
        return True
    return any(p.get('protocol', 'TCP') == protocol and p['port'] <= port <= p.get('endPort', p['port'])
               for p in rule['ports'])


def allowed(namespace, labels, direction, remote_ns, remote_labels, ip, port, protocol='TCP'):
    selected = [p['spec'] for p in POLICIES if p['metadata']['namespace'] == namespace
                and matches(p['spec']['podSelector'], labels) and direction in p['spec']['policyTypes']]
    if not selected:
        return True
    for spec in selected:
        for rule in spec.get(direction.lower(), []):
            if not port_matches(rule, port, protocol):
                continue
            # to / from を省略した rule は全送信元・全宛先を許可する。
            peers = rule.get('to' if direction == 'Egress' else 'from')
            if peers is None:
                return True
            for peer in peers:
                if 'ipBlock' in peer:
                    block = peer['ipBlock']
                    address = ipaddress.ip_address(ip)
                    if address in ipaddress.ip_network(block['cidr']) and not any(
                            address in ipaddress.ip_network(cidr) for cidr in block.get('except', [])):
                        return True
                elif matches(peer.get('namespaceSelector', {'matchLabels': {'kubernetes.io/metadata.name': namespace}}),
                             {'kubernetes.io/metadata.name': remote_ns}) and matches(peer.get('podSelector', {}), remote_labels):
                    return True
    return False


class NetworkPolicyTests(unittest.TestCase):
    def test_queue_metrics_require_the_monitoring_collector(self):
        for app, port in [('api-hub', 3000), ('media-api', 3000)]:
            self.assertTrue(allowed('sandbox', {'app': app}, 'Ingress', 'observability',
                                    {'app.kubernetes.io/name': 'victoria-metrics'}, '10.244.1.2', port))
            self.assertTrue(allowed('sandbox', {'app': app}, 'Ingress', 'observability',
                                    {'app.kubernetes.io/name': 'vmagent'}, '10.244.1.2', port))
            self.assertFalse(allowed('sandbox', {'app': app}, 'Ingress', 'observability',
                                     {'app.kubernetes.io/name': 'grafana'}, '10.244.1.2', port))
            self.assertFalse(allowed('sandbox', {'app': app}, 'Ingress', 'sandbox',
                                     {'app.kubernetes.io/name': 'victoria-metrics'}, '10.244.1.2', port))

    def test_tailnet_proxies_reach_only_their_own_service(self):
        proxy = {'tailscale.com/parent-resource': 'api-hub', 'tailscale.com/parent-resource-ns': 'sandbox'}
        self.assertTrue(allowed('sandbox', {'app': 'api-hub'}, 'Ingress', 'tailscale', proxy, '10.244.1.2', 3000))
        self.assertFalse(allowed('sandbox', {'app': 'cooklog'}, 'Ingress', 'tailscale', proxy, '10.244.1.2', 3000))
        self.assertFalse(allowed('sandbox', {'app': 'api-hub'}, 'Ingress', 'tailscale',
                                 {'tailscale.com/parent-resource': 'other'}, '10.244.1.2', 3000))

    def test_portfolio_and_cooklog_external_egress_is_domain_restricted(self):
        # 外向きは fqdn-egress.yaml の CiliumNetworkPolicy（toFQDNs）で絞る。NetworkPolicy では外に出さない。
        for app in ['portfolio', 'cooklog']:
            self.assertFalse(allowed('sandbox', {'app': app}, 'Egress', 'external', {}, '8.8.8.8', 443))
            self.assertFalse(allowed('sandbox', {'app': app}, 'Egress', 'external', {}, '8.8.8.8', 80))
            self.assertFalse(allowed('sandbox', {'app': app}, 'Egress', 'external', {}, '10.0.0.1', 443))
        gateway = {'app.kubernetes.io/name': 'nginx-gateway-nginx', 'gateway.networking.k8s.io/gateway-name': 'nginx-gateway'}
        self.assertTrue(allowed('sandbox', {'app': 'portfolio'}, 'Ingress', 'nginx-gateway', gateway, '10.244.1.2', 3000))
        self.assertFalse(allowed('sandbox', {'app': 'portfolio'}, 'Ingress', 'sandbox', {'app': 'other'}, '10.244.1.2', 3000))

    def test_cooklog_and_portfolio_fqdn_policies_name_their_domains(self):
        policies = [doc for doc in yaml.safe_load_all((ROOT / 'manifests/core/fqdn-egress.yaml').read_text()) if doc]
        by_app = {doc['spec']['endpointSelector']['matchLabels']['app']: doc for doc in policies}
        def fqdns(app):
            names = set()
            for rule in by_app[app]['spec']['egress']:
                for item in rule.get('toFQDNs', []):
                    names.update(item.values())
            return names
        self.assertEqual(fqdns('portfolio'), {'*.finance.yahoo.com', 'www.am.mufg.jp', 'www.rakuten-toushin.co.jp'})
        self.assertEqual(fqdns('cooklog'), {'delishkitchen.tv', 'www.kurashiru.com', 'www.sirogohan.com', 'slack.com', '*.slack.com'})
        self.assertEqual(fqdns('api-hub'), {'slack.com', 'files.slack.com'})

    def test_application_clients_require_the_database_opt_in_label(self):
        database = {'app.kubernetes.io/name': 'postgresql'}
        client = {'app': 'media-api', 'database.k8s-myhome.local/shared-postgresql': 'true'}
        self.assertTrue(allowed('sandbox', client, 'Egress', 'database', database, '10.244.1.2', 5432))
        self.assertTrue(allowed('database', database, 'Ingress', 'sandbox', client, '10.244.1.3', 5432))
        self.assertFalse(allowed('sandbox', {'app': 'media-api'}, 'Egress', 'database', database, '10.244.1.2', 5432))
        self.assertFalse(allowed('database', database, 'Ingress', 'sandbox', {'app': 'media-api'}, '10.244.1.3', 5432))

    def test_cnpg_operator_metrics_and_backups_are_allowed(self):
        postgres = {'app.kubernetes.io/name': 'postgresql'}
        operator = {'app.kubernetes.io/name': 'cloudnative-pg'}
        vmagent = {'app.kubernetes.io/name': 'vmagent'}
        grafana = {'app.kubernetes.io/name': 'grafana'}
        self.assertTrue(allowed('database', postgres, 'Ingress', 'cnpg-system', operator, '10.244.1.2', 8000))
        self.assertFalse(allowed('database', postgres, 'Ingress', 'cnpg-system', operator, '10.244.1.2', 5432))
        self.assertTrue(allowed('database', postgres, 'Ingress', 'observability', vmagent, '10.244.1.2', 9187))
        self.assertFalse(allowed('database', postgres, 'Ingress', 'observability', grafana, '10.244.1.2', 9187))
        rustfs = {'app.kubernetes.io/name': 'rustfs', 'app.kubernetes.io/instance': 'rustfs'}
        self.assertTrue(allowed('rustfs', rustfs, 'Ingress', 'database',
                                {'cnpg.io/cluster': 'postgresql-cnpg'}, '10.244.1.2', 9000))
        self.assertFalse(allowed('rustfs', rustfs, 'Ingress', 'database',
                                 {'app.kubernetes.io/name': 'unrelated'}, '10.244.1.2', 9000))

    def test_new_internal_api_clients_and_camera_metrics(self):
        for app in ['media-api', 'cooklog', 'hitomi-pdf-monitor']:
            self.assertTrue(allowed('sandbox', {'app': app}, 'Egress', 'sandbox', {'app': 'api-hub'}, '10.244.1.2', 3000))
            self.assertTrue(allowed('sandbox', {'app': 'api-hub'}, 'Ingress', 'sandbox', {'app': app}, '10.244.1.3', 3000))
        self.assertTrue(allowed('sandbox', {'app': 'home-camera-recorder'}, 'Ingress', 'observability',
                                {'app.kubernetes.io/name': 'victoria-metrics'}, '10.244.1.2', 9090))
        self.assertFalse(allowed('sandbox', {'app': 'home-camera-recorder'}, 'Ingress', 'sandbox',
                                 {'app': 'unrelated'}, '10.244.1.2', 9090))

    def test_hitomi_pdf_can_fetch_internal_rss_without_opening_other_lan_ports(self):
        gateway = {'app.kubernetes.io/name': 'nginx-gateway-nginx',
                   'gateway.networking.k8s.io/gateway-name': 'nginx-gateway'}
        for app in ['hitomi-pdf-monitor']:
            for address in ['192.168.122.100', '10.244.1.2']:
                self.assertTrue(allowed('sandbox', {'app': app}, 'Egress', 'nginx-gateway',
                                        gateway, address, 443))
            self.assertFalse(allowed('sandbox', {'app': app}, 'Egress', 'nginx-gateway',
                                     gateway, '192.168.122.100', 5432))
        self.assertFalse(allowed('sandbox', {'app': 'unrelated'}, 'Egress', 'nginx-gateway',
                                 gateway, '192.168.122.100', 443))

    def test_unlabelled_apps_cannot_reach_lan_or_internet(self):
        for ns in ['sandbox']:
            for ip in ['192.168.122.10', '192.168.10.7', '1.1.1.1']:
                self.assertFalse(allowed(ns, {}, 'Egress', '', {}, ip, 443))

    def test_clusterwide_default_deny_and_dns_apply_to_app_namespaces(self):
        # default-deny と DNS の許可は CiliumClusterwideNetworkPolicy（manifests/core/shared）でかける。
        for ns in ['sandbox', 'harbor']:
            self.assertFalse(allowed(ns, {}, 'Egress', '', {}, '1.1.1.1', 443))
            self.assertFalse(allowed(ns, {}, 'Ingress', 'sandbox', {'app': 'api-hub'}, '10.244.1.2', 3000))
        for protocol in ['TCP', 'UDP']:
            self.assertTrue(allowed('sandbox', {}, 'Egress', 'kube-system', {'k8s-app': 'kube-dns'},
                                    '10.244.1.2', 53, protocol))
        self.assertFalse(allowed('sandbox', {}, 'Egress', 'kube-system', {'k8s-app': 'other'}, '10.244.1.2', 53))

    def test_web_permission_does_not_open_private_network_or_other_ports(self):
        self.assertTrue(allowed('sandbox', {'app': 'hitomi-pdf-monitor'}, 'Egress', '', {}, '1.1.1.1', 443))
        for ip, port in [('192.168.122.10', 443), ('169.254.169.254', 80), ('1.1.1.1', 22)]:
            self.assertFalse(allowed('sandbox', {'app': 'hitomi-pdf-monitor'}, 'Egress', '', {}, ip, port))
        # api-hub の外向きは CiliumNetworkPolicy（Slack のドメインだけ）。NetworkPolicy では外へ出さない。
        self.assertFalse(allowed('sandbox', {'app': 'api-hub'}, 'Egress', '', {}, '1.1.1.1', 443))

    def test_hitomi_pdf_can_reach_rsshub_via_gateway_only_on_https(self):
        client = {'app': 'hitomi-pdf-monitor'}
        gateway = {'app.kubernetes.io/name': 'nginx-gateway-nginx',
                   'gateway.networking.k8s.io/gateway-name': 'nginx-gateway'}
        # Gateway VIP（DNAT 前）と Gateway Pod（DNAT 後）の両経路。
        for ns, labels, ip in [('', {}, '192.168.122.100'),
                               ('nginx-gateway', gateway, '10.244.1.250')]:
            self.assertTrue(allowed('sandbox', client, 'Egress', ns, labels, ip, 443))
            for port in [80, 1200, 6443]:
                self.assertFalse(allowed('sandbox', client, 'Egress', ns, labels, ip, port))
            self.assertFalse(allowed('sandbox', {'app': 'unrelated'}, 'Egress', ns, labels, ip, 443))
        for ns, labels, ip in [('sandbox', gateway, '10.244.1.250'),
                               ('nginx-gateway', {}, '10.244.1.250'),
                               ('', {}, '192.168.122.10')]:
            self.assertFalse(allowed('sandbox', client, 'Egress', ns, labels, ip, 443))

    def test_harbor_gateway_reaches_route_backends_only(self):
        gateway = {'app.kubernetes.io/name': 'nginx-gateway-nginx',
                   'gateway.networking.k8s.io/gateway-name': 'nginx-gateway'}
        for component in ['core', 'portal']:
            self.assertTrue(allowed('harbor', {'app': 'harbor', 'component': component},
                                    'Ingress', 'nginx-gateway', gateway, '10.244.1.2', 8080))
        for component in ['redis', 'registry', 'jobservice']:
            self.assertFalse(allowed('harbor', {'app': 'harbor', 'component': component},
                                     'Ingress', 'nginx-gateway', gateway, '10.244.1.2', 8080))

    def test_gateway_requires_both_namespace_and_labels(self):
        labels = {'app.kubernetes.io/name': 'nginx-gateway-nginx',
                  'gateway.networking.k8s.io/gateway-name': 'nginx-gateway'}
        self.assertTrue(allowed('sandbox', {'app': 'api-hub'}, 'Ingress', 'nginx-gateway', labels, '10.244.1.2', 3000))
        self.assertFalse(allowed('sandbox', {'app': 'api-hub'}, 'Ingress', 'sandbox', labels, '10.244.1.2', 3000))


if __name__ == '__main__':
    unittest.main()
