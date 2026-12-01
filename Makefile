# home-lab-k8s Makefile (task runner)

.DEFAULT_GOAL := help

.PHONY: help all phase1 vm phase2 k8s bootstrap phase5 verify validate validate-local recover kubelet-certificates
.PHONY: upgrade-safe auto-upgrade-plan auto-upgrade-install containerd add-runner

help:
	@echo "home-lab-k8s task runner"
	@echo ""
	@echo "構築:"
	@echo "  make all                  - phase1 -> phase2 -> bootstrap -> phase5 を順番に実行"
	@echo "  make phase1 / make vm     - ホストの準備"
	@echo "  make phase2 / make k8s    - VM と kubeadm クラスタの構築"
	@echo "  make bootstrap            - GitOps bootstrap（ArgoCD + root Application）"
	@echo "  make phase5 / make verify - kubeconfig の同期とクラスタの健全性の確認"
	@echo "  make kubelet-certificates - 全ノードの kubelet serving 証明書を検証"
	@echo ""
	@echo "保守:"
	@echo "  make recover              - Ubuntu 再起動後の k8s 復旧"
	@echo "  make upgrade-safe         - 健全性ゲート付きで kubernetes-version.txt の版へ更新"
	@echo "  make auto-upgrade-plan    - 自動更新が次に何をするか表示"
	@echo "  make containerd NODE=<node> VERSION=<containerd.io の版> - 1 ノードの containerd を更新/戻す"
	@echo ""
	@echo "検証:"
	@echo "  make validate             - Docker 内の mise toolchain で CI 相当の検証"
	@echo "  make validate-local       - ローカル導入済み toolchain で検証"
	@echo ""
	@echo "アプリ:"
	@echo "  make add-runner REPO=<name> - Tailscale OIDC workflow 生成（private は Secrets 登録）"

all phase1 vm phase2 k8s bootstrap phase5 verify upgrade-safe:
	@./automation/scripts/run.sh $@

kubelet-certificates:
	@./automation/scripts/kubelet-serving-certificates.sh

validate:
	@docker build -f automation/toolchain/Dockerfile --build-arg LOCAL_UID=$$(id -u) --build-arg LOCAL_GID=$$(id -g) -t k8s-myhome-validator .
	@docker run --rm -v "$$PWD":/work -w /work k8s-myhome-validator

validate-local:
	@automation/scripts/ci/validate.sh

recover:
	@./automation/scripts/recover-after-reboot.sh

auto-upgrade-plan:
	@./automation/scripts/upgrade/auto-upgrade.sh --dry-run

auto-upgrade-install:
	@./automation/host-setup/install-auto-upgrade.sh

containerd:
	@./automation/scripts/upgrade/containerd-upgrade.sh "$(NODE)" "$(VERSION)"

add-runner:
	@if [ -z "$(REPO)" ]; then \
		echo "REPO変数が必要です (例: make add-runner REPO=my-project)"; \
		exit 1; \
	fi
	@cd automation/scripts/github-actions && ./add-runner.sh "$(REPO)" "$(or $(STRATEGY),latest)" $(RUNNER_ARGS)
