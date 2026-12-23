"""CNPG の app ロールと DB の宣言を確認する。"""
from pathlib import Path
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[3]
MANIFEST = ROOT / 'manifests/platform/shared-postgresql/postgresql-cnpg-databases.yaml'
DATABASES = {'registry', 'api_hub', 'hitomi', 'media', 'market', 'cooklog', 'portfolio'}


class ApplicationDatabaseTest(unittest.TestCase):
    def test_app_role_and_databases_are_declared(self):
        docs = [doc for doc in yaml.safe_load_all(MANIFEST.read_text()) if doc]
        roles = [doc for doc in docs if doc['kind'] == 'DatabaseRole']
        self.assertEqual([role['spec']['name'] for role in roles], ['app'])
        role = roles[0]['spec']
        self.assertTrue(role['login'])
        self.assertEqual(role['connectionLimit'], 80)
        self.assertFalse(role.get('superuser', False))
        self.assertFalse(role.get('createdb', False))
        self.assertFalse(role.get('createrole', False))
        self.assertEqual(role['password'], {'mode': 'secret', 'secret': 'postgresql-cnpg-app'})
        databases = {doc['spec']['name']: doc['spec'] for doc in docs if doc['kind'] == 'Database'}
        self.assertEqual(set(databases), DATABASES)
        for name, spec in databases.items():
            with self.subTest(database=name):
                self.assertEqual(spec['owner'], 'app')
                self.assertEqual(spec['cluster']['name'], 'postgresql-cnpg')


if __name__ == '__main__':
    unittest.main()
