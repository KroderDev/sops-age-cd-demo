SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

TOOLBOX_IMAGE := petrel-lab-toolbox:latest
TOPOLOGY ?= separate
DOCKER_SOCK := /var/run/docker.sock
HOST_UID := $(shell id -u)
HOST_GID := $(shell id -g)
UID_GID := $(HOST_UID):$(HOST_GID)
SOCK_GID := $(shell stat -c '%g' $(DOCKER_SOCK) 2>/dev/null || stat -f '%g' $(DOCKER_SOCK) 2>/dev/null || echo 0)

# Mount the workspace at its exact host path so `act` passes valid host paths to the Docker daemon.
TOOLBOX_RUN = docker run --rm \
	--network host \
	-u $(UID_GID) \
	--group-add $(SOCK_GID) \
	--tmpfs /tmp/toolbox-home:rw,mode=1777 \
	-e HOME=/tmp/toolbox-home \
	-e ACT_RUNNER_IMAGE \
	-e "LAB_TOPOLOGY=$(TOPOLOGY)" \
	-e "LAB_GIT_SHA=$$(git rev-parse --verify HEAD 2>/dev/null || true)" \
	-e "LAB_GIT_REF=$$(git symbolic-ref -q HEAD 2>/dev/null || true)" \
	-v $(DOCKER_SOCK):$(DOCKER_SOCK) \
	-v "$(CURDIR):$(CURDIR)" \
	-w "$(CURDIR)" \
	$(TOOLBOX_IMAGE)

.PHONY: help test toolbox-build lab-up lab-demo lab-test-secrets lab-test-isolation lab-rollback lab-status lab-shell lab-down lab-clean

help: ## Muestra los comandos disponibles
	@awk 'BEGIN {FS = ":.*## "; printf "\nUso:\n  make \033[36m<target>\033[0m\n\nTargets:\n"} /^[a-zA-Z0-9_-]+:.*?## / {printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)
	@echo ""

test: ## Ejecuta las pruebas unitarias de la API
	@if command -v node >/dev/null 2>&1; then \
		node --test test/server.test.js; \
	else \
		$(MAKE) toolbox-build >/dev/null && $(TOOLBOX_RUN) node --test test/server.test.js; \
	fi

toolbox-build: ## Construye el contenedor toolbox efímero (act + sops + age + docker-cli + node)
	docker build --build-arg TOOLBOX_UID=$(HOST_UID) --build-arg TOOLBOX_GID=$(HOST_GID) \
		-t $(TOOLBOX_IMAGE) lab/toolbox

lab-up: toolbox-build ## Levanta registry local y VMs simuladas (TOPOLOGY=separate|single)
	$(TOOLBOX_RUN) bash lab/run-act-lab.sh up

lab-demo: toolbox-build ## Ejecuta el pipeline completo (build -> staging -> prod) con act
	$(TOOLBOX_RUN) bash lab/run-act-lab.sh demo

lab-test-secrets: toolbox-build ## Prueba entorno incorrecto, fallo de Compose y rollback automático
	$(TOOLBOX_RUN) bash lab/test-secret-rollout.sh

lab-test-isolation: toolbox-build ## Verifica aislamiento entre staging y prod (requiere TOPOLOGY=single)
	$(TOOLBOX_RUN) bash lab/test-isolation.sh

lab-rollback: toolbox-build ## Ejecuta rollback manual (uso: make lab-rollback ENV=staging TAG=<sha>)
	@if [ -z "$(ENV)" ] || [ -z "$(TAG)" ]; then \
		echo "Uso: make lab-rollback ENV=<staging|prod> TAG=<image_tag>" >&2; \
		exit 1; \
	fi
	$(TOOLBOX_RUN) bash lab/run-act-lab.sh rollback "$(ENV)" "$(TAG)"

lab-status: toolbox-build ## Muestra el estado del lab y consulta /info en staging y prod
	$(TOOLBOX_RUN) bash lab/run-act-lab.sh status

lab-shell: toolbox-build ## Abre una shell interactiva dentro del toolbox (con act, sops, age y docker)
	docker run --rm -it \
		--network host \
		-u $(UID_GID) \
		--group-add $(SOCK_GID) \
		--tmpfs /tmp/toolbox-home:rw,mode=1777 \
		-e HOME=/tmp/toolbox-home \
		-v $(DOCKER_SOCK):$(DOCKER_SOCK) \
		-v "$(CURDIR):$(CURDIR)" \
		-w "$(CURDIR)" \
		$(TOOLBOX_IMAGE) bash

lab-down: ## Detiene el lab, restaura .sops.yaml y limpia las claves temporales
	@if docker image inspect $(TOOLBOX_IMAGE) >/dev/null 2>&1; then \
		$(TOOLBOX_RUN) bash lab/run-act-lab.sh down; \
	else \
		bash lab/run-act-lab.sh down; \
	fi

lab-clean: lab-down ## Detiene el lab y elimina las imágenes Docker locales del laboratorio
	-docker rmi $(TOOLBOX_IMAGE) petrel-lab-vm:latest lab-vm-staging lab-vm-prod 2>/dev/null || true
