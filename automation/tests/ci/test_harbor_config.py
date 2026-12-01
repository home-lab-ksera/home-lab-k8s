"""Harbor の設定ジョブが、違うところだけを直すことを、偽の Harbor API で検証する。"""

import copy
import importlib.util
import io
import json
from pathlib import Path
import unittest
from contextlib import redirect_stdout


ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("harbor_config", ROOT / "manifests/platform/harbor/scripts/harbor-config.py")
harbor_config = importlib.util.module_from_spec(spec)
spec.loader.exec_module(harbor_config)
CONFIG = json.loads((ROOT / "manifests/platform/harbor/config/harbor-config.json").read_text())
PROJECT = CONFIG["projects"][0]


def live_state():
    """今の本番と同じ状態（2026-12-01 に API で読んだもの）。"""
    project = {"name": "sandbox", "project_id": 2, "metadata": {"public": "false", "retention_id": "1"}}
    retention = harbor_config.retention_policy(project, PROJECT["retention"])
    retention["id"] = 1
    # Harbor は extras を文字列で返し、キーの並びも違う。
    retention["rules"][0]["tag_selectors"][0]["extras"] = '{"untagged":true}'
    robots = [
        {"id": 2, "name": "robot$sandbox+ci-push", "description": "", "level": "project", "duration": -1,
         "disable": False, "permissions": harbor_config.robot_permissions("sandbox", ["pull", "push"])},
        {"id": 3, "name": "robot$sandbox+image-updater-pull", "description": "", "level": "project", "duration": -1,
         "disable": False, "permissions": harbor_config.robot_permissions("sandbox", ["pull"])},
    ]
    gc = {"schedule": {"type": "Custom", "cron": "0 30 18 * * *"},
          "job_parameters": json.dumps({"delete_tag": False, "delete_untagged": False, "workers": 1})}
    return {"project": project, "quota": 4294967296, "retention": retention, "robots": robots, "gc": gc,
            "secrets": {"robot$sandbox+image-updater-pull": "good"}}


class FakeHarbor(harbor_config.Harbor):
    def __init__(self, state, dry_run=False):
        super().__init__("http://harbor", "admin", "pw", dry_run)
        self.state = state
        self.writes = []

    def request(self, method, path, body=None, auth=None, ok=(200, 201)):
        state = self.state
        if method != "GET":
            self.writes.append((method, path.split("?")[0], body))
        if method == "GET" and path == "/api/v2.0/projects/sandbox":
            return (200, copy.deepcopy(state["project"])) if state["project"] else (404, None)
        if method == "GET" and path.startswith("/api/v2.0/quotas"):
            return 200, [{"id": 7, "hard": {"storage": state["quota"]}}]
        if method == "GET" and path.startswith("/api/v2.0/retentions/"):
            return 200, copy.deepcopy(state["retention"])
        if method == "GET" and path.startswith("/api/v2.0/robots"):
            return 200, copy.deepcopy(state["robots"])
        if method == "GET" and path == "/api/v2.0/system/gc/schedule":
            return (200, copy.deepcopy(state["gc"])) if state["gc"] else (404, None)
        if method == "GET" and path.startswith("/service/token"):
            user, _, secret = __import__("base64").b64decode(auth.split()[1]).decode().partition(":")
            return (200 if state["secrets"].get(user) == secret else 401), None
        if method == "POST" and path == "/api/v2.0/projects":
            state["project"] = {"name": "sandbox", "project_id": 9, "metadata": {"public": body["metadata"]["public"]}}
            state["quota"] = body["storage_limit"]
            return 201, None
        if method == "POST" and path == "/api/v2.0/robots":
            return 201, {"id": 10, "name": f"robot$sandbox+{body['name']}", "secret": "generated"}
        return 200, None


def run(state, env=None, dry_run=False):
    harbor = FakeHarbor(state, dry_run)
    with redirect_stdout(io.StringIO()) as out:
        project = harbor_config.ensure_project(harbor, PROJECT)
        harbor_config.ensure_retention(harbor, project, PROJECT["retention"])
        harbor_config.ensure_robots(harbor, project, PROJECT["robots"], env or {})
        harbor_config.ensure_gc(harbor, CONFIG["gc"])
    return harbor, out.getvalue()


class HarborConfigTests(unittest.TestCase):
    def test_live_state_needs_no_change(self):
        harbor, _ = run(live_state(), {"ROBOT_SECRET_IMAGE_UPDATER_PULL": "good"})
        self.assertEqual(harbor.writes, [])

    def test_drift_is_fixed_one_by_one(self):
        state = live_state()
        state["quota"] = 1
        state["retention"]["rules"][0]["params"]["latestPushedK"] = 3
        state["robots"][1]["disable"] = True
        state["gc"]["job_parameters"] = json.dumps({"delete_untagged": True, "workers": 1})
        harbor, _ = run(state, {"ROBOT_SECRET_IMAGE_UPDATER_PULL": "rotated"})
        writes = [(method, path) for method, path, _ in harbor.writes]
        self.assertEqual(writes, [
            ("PUT", "/api/v2.0/quotas/7"),
            ("PUT", "/api/v2.0/retentions/1"),
            ("PUT", "/api/v2.0/robots/3"),
            ("PATCH", "/api/v2.0/robots/3"),
            ("PUT", "/api/v2.0/system/gc/schedule"),
        ])
        robot = harbor.writes[2][2]
        self.assertEqual(robot["name"], "robot$sandbox+image-updater-pull")
        self.assertFalse(robot["disable"])
        self.assertEqual(harbor.writes[3][2], {"secret": "rotated"})

    def test_rebuilt_harbor_gets_everything(self):
        state = live_state()
        state.update(project=None, robots=[], gc=None, secrets={})
        harbor, out = run(state, {"ROBOT_SECRET_IMAGE_UPDATER_PULL": "from-esc"})
        writes = [(method, path) for method, path, _ in harbor.writes]
        self.assertEqual(writes, [
            ("POST", "/api/v2.0/projects"),
            ("POST", "/api/v2.0/retentions"),
            ("POST", "/api/v2.0/robots"),
            ("POST", "/api/v2.0/robots"),
            ("PATCH", "/api/v2.0/robots/10"),
            ("POST", "/api/v2.0/system/gc/schedule"),
        ])
        self.assertEqual(harbor.writes[1][2]["scope"], {"level": "project", "ref": 9})
        self.assertEqual(harbor.writes[4][2], {"secret": "from-esc"})
        # 管理していない secret は出力しない。
        self.assertIn("ci-push の secret は管理していません", out)
        self.assertNotIn("generated", out)

    def test_dry_run_writes_nothing(self):
        state = live_state()
        state.update(project=None, robots=[], gc=None)
        harbor, out = run(state, dry_run=True)
        self.assertEqual(harbor.writes, [])
        self.assertIn("[dry-run] project sandbox を作る", out)
        self.assertTrue(harbor.changes)


if __name__ == "__main__":
    unittest.main()
