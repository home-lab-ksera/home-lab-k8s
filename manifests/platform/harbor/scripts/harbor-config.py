"""Harbor の DB にしかない設定（project、quota、保持ルール、GC、Robot Account）を、Git の宣言に揃える。

宣言は harbor-config.json。違うところだけを API で直し、何を直したかを出力する。
--dry-run では直さずに違いだけを出す。違いがあれば終了コード 2 で終わる。
Robot Account の secret は、環境変数 ROBOT_SECRET_<名前>（- は _、大文字）があるものだけを揃える。
"""
import argparse
import base64
import json
import os
from pathlib import Path
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


class Harbor:
    def __init__(self, base, username, password, dry_run):
        self.base = base.rstrip('/')
        self.auth = 'Basic ' + base64.b64encode(f'{username}:{password}'.encode()).decode()
        self.dry_run = dry_run
        self.changes = []

    def request(self, method, path, body=None, auth=None, ok=(200, 201)):
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(self.base + path, data=data, method=method, headers={
            'Authorization': auth or self.auth, 'Content-Type': 'application/json',
            'Accept': 'application/json', 'X-Is-Resource-Name': 'true',
        })
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                text = response.read()
                status = response.status
        except urllib.error.HTTPError as error:
            text, status = error.read(), error.code
        if status not in ok:
            # 応答本文には認証情報が入らないが、長いので切り詰める。
            raise RuntimeError(f'{method} {path}: HTTP {status} {text[:200]!r}')
        return status, (json.loads(text) if text.strip() else None)

    def get(self, path, ok=(200,)):
        return self.request('GET', path, ok=ok)

    def change(self, message, method, path, body):
        self.changes.append(message)
        print(('[dry-run] ' if self.dry_run else '') + message)
        if not self.dry_run:
            return self.request(method, path, body)[1]
        return None


def wait_ready(harbor, timeout):
    deadline = time.monotonic() + timeout
    while True:
        try:
            _, health = harbor.get('/api/v2.0/health')
            if health and health.get('status') == 'healthy':
                return
        except Exception:
            pass
        if time.monotonic() > deadline:
            raise RuntimeError('Harbor が healthy になりません')
        time.sleep(10)


def ensure_project(harbor, spec):
    name = spec['name']
    public = 'true' if spec.get('public') else 'false'
    status, project = harbor.get(f'/api/v2.0/projects/{name}', ok=(200, 404))
    if status == 404:
        harbor.change(f'project {name} を作る', 'POST', '/api/v2.0/projects', {
            'project_name': name, 'metadata': {'public': public}, 'storage_limit': spec['storage_limit'],
        })
        if harbor.dry_run:
            return None
        _, project = harbor.get(f'/api/v2.0/projects/{name}')
    if project['metadata'].get('public') != public:
        harbor.change(f'project {name} の公開を {public} にする', 'PUT', f'/api/v2.0/projects/{name}',
                      {'metadata': {'public': public}})
    _, quotas = harbor.get(f'/api/v2.0/quotas?reference=project&reference_id={project["project_id"]}')
    for quota in quotas or []:
        if quota['hard'].get('storage') != spec['storage_limit']:
            harbor.change(f'project {name} の quota を {spec["storage_limit"]} バイトにする', 'PUT',
                          f'/api/v2.0/quotas/{quota["id"]}', {'hard': {'storage': spec['storage_limit']}})
    return project


def retention_policy(project, spec):
    return {
        'algorithm': 'or',
        'rules': [{
            'action': 'retain',
            'template': 'latestPushedK',
            'params': {'latestPushedK': spec['latest_pushed']},
            'scope_selectors': {'repository': [{'kind': 'doublestar', 'decoration': 'repoMatches', 'pattern': '**'}]},
            'tag_selectors': [{'kind': 'doublestar', 'decoration': 'matches', 'pattern': '**',
                               'extras': json.dumps({'untagged': True})}],
        }],
        'trigger': {'kind': 'Schedule', 'settings': {'cron': spec['cron']}},
        'scope': {'level': 'project', 'ref': project['project_id']},
    }


def same_retention(current, wanted):
    def rules(policy):
        return [{k: rule.get(k) for k in ('action', 'template', 'params', 'scope_selectors', 'tag_selectors')}
                for rule in policy.get('rules') or []]

    def normalize(rule_list):
        for rule in rule_list:
            for selector in rule['tag_selectors'] or []:
                selector['extras'] = json.loads(selector.get('extras') or '{}')
        return rule_list

    return (current.get('algorithm') == wanted['algorithm']
            and normalize(rules(current)) == normalize(rules(wanted))
            and (current.get('trigger') or {}).get('settings', {}).get('cron') == wanted['trigger']['settings']['cron'])


def ensure_retention(harbor, project, spec):
    if project is None:
        print(f'[dry-run] 保持ルール: project ができてから設定する')
        return
    name = project['name']
    wanted = retention_policy(project, spec)
    retention_id = project['metadata'].get('retention_id')
    if not retention_id:
        harbor.change(f'project {name} に保持ルールを作る', 'POST', '/api/v2.0/retentions', wanted)
        return
    _, current = harbor.get(f'/api/v2.0/retentions/{retention_id}')
    if not same_retention(current, wanted):
        harbor.change(f'project {name} の保持ルールを直す', 'PUT', f'/api/v2.0/retentions/{retention_id}',
                      dict(wanted, id=int(retention_id)))


def robot_permissions(project_name, actions):
    return [{'kind': 'project', 'namespace': project_name,
             'access': [{'resource': 'repository', 'action': action} for action in actions]}]


def permission_set(permissions):
    return sorted((p['kind'], p['namespace'], a['resource'], a['action'])
                  for p in permissions or [] for a in p['access'])


def secret_works(harbor, full_name, secret, project_name):
    # registry の token endpoint は、認証情報が違うと 401 を返す。
    auth = 'Basic ' + base64.b64encode(f'{full_name}:{secret}'.encode()).decode()
    scope = urllib.parse.quote(f'repository:{project_name}/harbor-config-check:pull')
    status, _ = harbor.request('GET', f'/service/token?service=harbor-registry&scope={scope}',
                               auth=auth, ok=(200, 401))
    return status == 200


def ensure_robots(harbor, project, specs, env):
    if project is None:
        for spec in specs:
            print(f'[dry-run] robot {spec["name"]}: project ができてから作る')
        return
    project_name = project['name']
    query = urllib.parse.quote(f'Level=project,ProjectID={project["project_id"]}')
    _, robots = harbor.get(f'/api/v2.0/robots?q={query}&page_size=100')
    by_name = {robot['name']: robot for robot in robots or []}
    for spec in specs:
        full_name = f'robot${project_name}+{spec["name"]}'
        wanted = robot_permissions(project_name, spec['actions'])
        secret = env.get('ROBOT_SECRET_' + spec['name'].upper().replace('-', '_'))
        robot = by_name.get(full_name)
        if robot is None:
            created = harbor.change(f'robot {full_name} を作る', 'POST', '/api/v2.0/robots', {
                'name': spec['name'], 'description': spec.get('description', ''), 'level': 'project',
                'duration': -1, 'disable': False, 'permissions': wanted,
            })
            if created and secret:
                harbor.change(f'robot {full_name} の secret を宣言の値にする', 'PATCH',
                              f'/api/v2.0/robots/{created["id"]}', {'secret': secret})
            elif created:
                print(f'robot {full_name} の secret は管理していません。UI で作り直し、使う側に登録してください')
            continue
        if robot['disable'] or permission_set(robot['permissions']) != permission_set(wanted):
            body = {k: robot[k] for k in ('name', 'description', 'level', 'duration')}
            body.update(disable=False, permissions=wanted)
            harbor.change(f'robot {full_name} の権限と有効化を直す', 'PUT', f'/api/v2.0/robots/{robot["id"]}', body)
        if secret and not secret_works(harbor, full_name, secret, project_name):
            harbor.change(f'robot {full_name} の secret を宣言の値にする', 'PATCH',
                          f'/api/v2.0/robots/{robot["id"]}', {'secret': secret})


def ensure_gc(harbor, spec):
    wanted_params = {'delete_untagged': spec['delete_untagged'], 'workers': spec['workers']}
    status, current = harbor.get('/api/v2.0/system/gc/schedule', ok=(200, 404))
    schedule = (current or {}).get('schedule') or {}
    params = json.loads((current or {}).get('job_parameters') or '{}')
    if schedule.get('cron') == spec['cron'] and all(params.get(k) == v for k, v in wanted_params.items()):
        return
    body = {'schedule': {'type': 'Custom', 'cron': spec['cron']}, 'parameters': wanted_params}
    method = 'PUT' if status == 200 and schedule.get('type') not in (None, '', 'None') else 'POST'
    harbor.change('GC の予定を直す', method, '/api/v2.0/system/gc/schedule', body)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', default='/config/harbor-config.json')
    parser.add_argument('--dry-run', action='store_true')
    args = parser.parse_args()
    config = json.loads(Path(args.config).read_text())
    harbor = Harbor(os.environ.get('HARBOR_URL', 'http://harbor-core:80'),
                    os.environ['HARBOR_USERNAME'], os.environ['HARBOR_PASSWORD'], args.dry_run)
    wait_ready(harbor, int(os.environ.get('HARBOR_WAIT_SECONDS', '600')))
    for spec in config['projects']:
        project = ensure_project(harbor, spec)
        ensure_retention(harbor, project, spec['retention'])
        ensure_robots(harbor, project, spec.get('robots', []), os.environ)
    ensure_gc(harbor, config['gc'])
    if not harbor.changes:
        print('宣言どおりです')
    return 2 if args.dry_run and harbor.changes else 0


if __name__ == '__main__':
    sys.exit(main())
