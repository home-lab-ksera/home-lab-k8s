import importlib.util
from pathlib import Path
import tempfile
import unittest

import yaml

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/ci/gitops-check.py"
spec = importlib.util.spec_from_file_location("gitops_check", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class GitOpsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.app = {
            "apiVersion": "argoproj.io/v1alpha1", "kind": "Application",
            "metadata": {"name": "demo", "namespace": "argocd"},
            "spec": {"source": {"repoURL": module.REPO_URL,
                                "targetRevision": "HEAD", "path": "manifests/apps/demo"}},
        }
        self.write("manifests/apps/demo/kustomization.yaml", {"resources": []})
        self.write("manifests/bootstrap/applications/kustomization.yaml", {"resources": ["demo.yaml"]})
        self.save_app()

    def write(self, name, data):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(yaml.safe_dump(data))

    def save_app(self):
        self.write("manifests/bootstrap/applications/demo.yaml", self.app)

    def check_error(self, expected):
        self.save_app()
        self.assertTrue(any(expected in issue for issue in module.check(self.root)), expected)

    def test_valid(self):
        self.assertEqual(module.check(self.root), [])

    def test_missing_source(self):
        self.app["spec"]["source"]["path"] = "manifests/apps/typo"
        self.check_error("source path does not exist")

    def test_path_escape(self):
        self.app["spec"]["source"]["path"] = "../"
        self.check_error("source path does not exist inside repository")

    def test_revision_including_multisource(self):
        source = self.app["spec"].pop("source")
        source["targetRevision"] = "develop"
        self.app["spec"]["sources"] = [source]
        self.check_error("targetRevision must be HEAD")

    def test_prune_false_is_rejected(self):
        self.app["spec"]["syncPolicy"] = {"automated": {"prune": False}}
        self.check_error("Application must use prune: true")

    def test_external_secret_placement(self):
        self.write("manifests/apps/demo/secret.yaml", {"apiVersion": "external-secrets.io/v1", "kind": "ExternalSecret",
                                                       "metadata": {"name": "s", "namespace": "sandbox"}})
        self.check_error("ExternalSecret must live under")

    def test_duplicate_source_path(self):
        other = dict(self.app, metadata={"name": "other", "namespace": "argocd"})
        self.write("manifests/bootstrap/applications/other.yaml", other)
        self.write("manifests/bootstrap/applications/kustomization.yaml", {"resources": ["demo.yaml", "other.yaml"]})
        self.check_error("is also used by")

    def test_rendered_collision_between_applications(self):
        config_map = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "same", "namespace": "sandbox"}}
        for app in ("demo", "second"):
            self.write(f"manifests/apps/{app}/cm.yaml", config_map)
            self.write(f"manifests/apps/{app}/kustomization.yaml", {"resources": ["cm.yaml"]})
        second = {**self.app, "metadata": {"name": "second", "namespace": "argocd"},
                  "spec": {"source": {**self.app["spec"]["source"], "path": "manifests/apps/second"}}}
        self.write("manifests/bootstrap/applications/second.yaml", second)
        self.write("manifests/bootstrap/applications/kustomization.yaml", {"resources": ["demo.yaml", "second.yaml"]})
        self.check_error("ConfigMap/sandbox/same is rendered by more than one Application: demo, second")

    def test_same_resource_in_another_cluster_is_not_collision(self):
        config_map = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "same", "namespace": "sandbox"}}
        for app in ("demo", "second"):
            self.write(f"manifests/apps/{app}/cm.yaml", config_map)
            self.write(f"manifests/apps/{app}/kustomization.yaml", {"resources": ["cm.yaml"]})
        second = {**self.app, "metadata": {"name": "second", "namespace": "argocd"},
                  "spec": {"source": {**self.app["spec"]["source"], "path": "manifests/apps/second"},
                           "destination": {"name": "oci", "namespace": "sandbox"}}}
        self.write("manifests/bootstrap/applications/second.yaml", second)
        self.write("manifests/bootstrap/applications/kustomization.yaml", {"resources": ["demo.yaml", "second.yaml"]})
        self.save_app()
        self.assertFalse(any("more than one Application" in issue for issue in module.check(self.root)))

    def test_cluster_scoped_collision_ignores_default_namespace(self):
        namespace = {"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "shared"}}
        for app in ("demo", "second"):
            self.write(f"manifests/apps/{app}/ns.yaml", namespace)
            self.write(f"manifests/apps/{app}/kustomization.yaml", {"resources": ["ns.yaml"]})
        self.app["spec"]["destination"] = {"namespace": "one"}
        second = {**self.app, "metadata": {"name": "second", "namespace": "argocd"},
                  "spec": {"source": {**self.app["spec"]["source"], "path": "manifests/apps/second"},
                           "destination": {"namespace": "two"}}}
        self.write("manifests/bootstrap/applications/second.yaml", second)
        self.write("manifests/bootstrap/applications/kustomization.yaml", {"resources": ["demo.yaml", "second.yaml"]})
        self.check_error("Namespace//shared is rendered by more than one Application: demo, second")

    def test_missing_kustomization(self):
        (self.root / "manifests/apps/demo/kustomization.yaml").unlink()
        self.check_error("source has no Kustomization")

    def test_unregistered_application(self):
        self.write("manifests/bootstrap/applications/kustomization.yaml", {"resources": []})
        self.check_error("not included in bootstrap")

    def test_unowned_workload(self):
        self.write("manifests/apps/orphan/kustomization.yaml", {"resources": []})
        self.check_error("no bootstrap Application owns this app")

    def test_directory_include(self):
        self.app["spec"]["source"]["directory"] = {"include": "resource.yaml"}
        self.check_error("directory.include file is missing")
        self.write("manifests/apps/demo/resource.yaml", {"kind": "ConfigMap"})
        self.assertEqual(module.check(self.root), [])

    def test_unsupported_include_fails_closed(self):
        self.app["spec"]["source"]["directory"] = {"include": "*.yaml"}
        self.check_error("one explicit YAML file")

    def test_external_helm_source(self):
        self.app["spec"]["sources"] = [self.app["spec"].pop("source"),
                                        {"repoURL": "https://charts.example.com", "chart": "example", "targetRevision": "1.0"}]
        self.save_app()
        self.assertEqual(module.check(self.root), [])

    def test_rollout_first_party_latest_outside_sandbox(self):
        rollout = {"apiVersion": "argoproj.io/v1alpha1", "kind": "Rollout",
                   "metadata": {"name": "demo", "namespace": "default"},
                   "spec": {"template": {"spec": {"containers": [
                       {"name": "app", "image": "harbor.internal.qroksera.com/sandbox/demo:latest"}]}}}}
        self.write("manifests/apps/demo/rollout.yaml", rollout)
        self.write("manifests/apps/demo/kustomization.yaml", {"resources": ["rollout.yaml"]})
        self.check_error("uses first-party :latest outside sandbox")

    def test_failed_bootstrap_render(self):
        self.write("manifests/bootstrap/applications/kustomization.yaml", {"resources": ["missing.yaml"]})
        self.check_error("bootstrap render failed")


if __name__ == "__main__":
    unittest.main()
