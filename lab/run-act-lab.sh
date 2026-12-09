#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAB_DIR="${ROOT_DIR}/lab"
STATE_DIR="${LAB_DIR}/state"
COMPOSE_FILE="${LAB_DIR}/docker-compose.lab.yml"

ACT_RUNNER_IMAGE="${ACT_RUNNER_IMAGE:-petrel-lab-toolbox:latest}"
LAB_REPO="${LAB_REPO:-local/petrel}"
ENVS=(staging prod)

# Topology chosen at `up` (LAB_TOPOLOGY=separate|single) and remembered for later commands.
topology() {
  if [[ -f "${STATE_DIR}/topology" ]]; then
    cat "${STATE_DIR}/topology"
  else
    printf '%s\n' "${LAB_TOPOLOGY:-separate}"
  fi
}

lab_compose() {
  docker compose -f "$COMPOSE_FILE" --profile "$(topology)" "$@"
}

# SSH port of the simulated VM that hosts an environment.
vm_port() {
  if [[ "$(topology)" == single ]]; then
    echo 2223
  elif [[ "$1" == prod ]]; then
    echo 2222
  else
    echo 2221
  fi
}

# Host port forwarded to the environment's app (see lab/vm/entrypoint.sh).
info_port() {
  if [[ "$1" == prod ]]; then echo 18082; else echo 18081; fi
}

resolve_act_cmd() {
  if command -v act > /dev/null 2>&1; then
    echo "act"
  elif command -v gh > /dev/null 2>&1 && grep -q 'act' < <(gh extension list 2> /dev/null); then
    echo "gh act"
  else
    echo "No se encontró 'act' ni la extensión 'gh act'." >&2
    echo "Instálalo con: gh extension install https://github.com/nektos/gh-act" >&2
    exit 1
  fi
}

require_tools() {
  local missing=()
  for cmd in docker ssh-keygen age-keygen sops curl; do
    command -v "$cmd" > /dev/null 2>&1 || missing+=("$cmd")
  done
  if [[ "${#missing[@]}" -gt 0 ]]; then
    echo "Faltan herramientas requeridas en tu máquina: ${missing[*]}" >&2
    exit 1
  fi
}

run_act() (
  local workflow="$1" act_bin git_sha git_ref workflow_dir
  shift
  act_bin="$(resolve_act_cmd)"
  # act does not implement GitHub's queue setting and rejects it during parsing.
  # Leave the checked-in workflow intact and use a temporary copy for the lab.
  workflow_dir="$(mktemp -d)"
  trap 'rm -rf -- "$workflow_dir"' EXIT
  sed '/^      queue: max$/d' "$workflow" > "$workflow_dir/${workflow##*/}"
  # Linked worktrees refer to Git metadata outside the mounted project directory.
  git_sha="${LAB_GIT_SHA:-$(git rev-parse --verify HEAD)}"
  git_ref="${LAB_GIT_REF:-$(git symbolic-ref -q HEAD 2> /dev/null || printf '%s' refs/heads/main)}"

  # act has no GitHub Environments, so per-environment secrets use the STAGING_/PROD_ prefixes.
  local -x VM_HOST=127.0.0.1
  local -x STAGING_VM_USER=deploy-staging PROD_VM_USER=deploy-prod
  local -x STAGING_VM_SSH_KEY PROD_VM_SSH_KEY STAGING_SOPS_AGE_KEY PROD_SOPS_AGE_KEY
  STAGING_VM_SSH_KEY="$(< "${STATE_DIR}/ssh/staging")"
  PROD_VM_SSH_KEY="$(< "${STATE_DIR}/ssh/prod")"
  STAGING_SOPS_AGE_KEY="$(< "${STATE_DIR}/staging.agekey")"
  PROD_SOPS_AGE_KEY="$(< "${STATE_DIR}/prod.agekey")"

  # Pass only secret names on the command line. act reads their values from the environment.
  $act_bin "$@" -W "$workflow_dir/${workflow##*/}" -P "ubuntu-latest=${ACT_RUNNER_IMAGE}" --network host --pull=false \
    --action-cache-path "${STATE_DIR}/act-cache" \
    --env "GITHUB_REPOSITORY=${LAB_REPO}" --env "SHA_REF=${git_sha}" --env "GITHUB_REF=${git_ref}" \
    --env-file '' --secret-file '' --var-file "${STATE_DIR}/.vars" \
    --secret VM_HOST --secret 'GITHUB_TOKEN=' \
    --secret STAGING_VM_USER --secret STAGING_VM_SSH_KEY --secret STAGING_SOPS_AGE_KEY \
    --secret PROD_VM_USER --secret PROD_VM_SSH_KEY --secret PROD_SOPS_AGE_KEY
)

wait_for_env() {
  local env_name="$1" port
  port="$(vm_port "$env_name")"
  echo "==> Esperando a ${env_name} (deploy-${env_name}@127.0.0.1:${port}) con sshd y dockerd rootless listos..."
  for _ in $(seq 1 60); do
    if ssh -i "${STATE_DIR}/ssh/${env_name}" -p "$port" -o BatchMode=yes -o ConnectTimeout=2 \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
      "deploy-${env_name}@127.0.0.1" 'DOCKER_HOST="unix:///run/user/$(id -u)/docker.sock" docker info > /dev/null 2>&1' 2> /dev/null; then
      echo "==> ${env_name} listo."
      return 0
    fi
    sleep 2
  done
  echo "Timeout esperando a ${env_name}." >&2
  exit 1
}

cmd_up() {
  require_tools
  local requested="${LAB_TOPOLOGY:-separate}"
  if [[ ! "$requested" =~ ^(separate|single)$ ]]; then
    echo "TOPOLOGY inválida: '${requested}'. Usa 'separate' o 'single'." >&2
    exit 1
  fi
  if [[ -f "${STATE_DIR}/topology" && "$(topology)" != "$requested" ]]; then
    echo "El laboratorio ya está levantado con TOPOLOGY=$(topology). Ejecuta 'make lab-down' antes de cambiarla." >&2
    exit 1
  fi
  mkdir -p "${STATE_DIR}"
  chmod 700 "${STATE_DIR}"
  mkdir -p "${STATE_DIR}/ssh/pub"
  printf '%s\n' "$requested" > "${STATE_DIR}/topology"

  # One SSH key and one age key per environment: neither credential works for the other environment.
  local env_name
  for env_name in "${ENVS[@]}"; do
    if [[ ! -f "${STATE_DIR}/ssh/${env_name}" ]]; then
      ssh-keygen -t ed25519 -N "" -f "${STATE_DIR}/ssh/${env_name}" -C "petrel-act-lab-${env_name}" > /dev/null
    fi
    cp "${STATE_DIR}/ssh/${env_name}.pub" "${STATE_DIR}/ssh/pub/${env_name}.pub"
    if [[ ! -f "${STATE_DIR}/${env_name}.agekey" ]]; then
      age-keygen -o "${STATE_DIR}/${env_name}.agekey" 2> /dev/null
    fi
  done

  local pub_staging pub_prod
  pub_staging="$(grep -oE 'age1[a-z0-9]+' "${STATE_DIR}/staging.agekey")"
  pub_prod="$(grep -oE 'age1[a-z0-9]+' "${STATE_DIR}/prod.agekey")"

  if [[ ! -f "${STATE_DIR}/.sops.yaml.orig" ]]; then
    cp "${ROOT_DIR}/.sops.yaml" "${STATE_DIR}/.sops.yaml.orig"
  fi

  cat > "${ROOT_DIR}/.sops.yaml" << EOF
creation_rules:
  - path_regex: ^secrets\.staging\.enc\.yaml$
    age: >-
      ${pub_staging}
  - path_regex: ^secrets\.prod\.enc\.yaml$
    age: >-
      ${pub_prod}
EOF

  if [[ ! -f "${ROOT_DIR}/secrets.staging.enc.yaml" ]]; then
    cat > "${ROOT_DIR}/secrets.staging.enc.yaml" << 'EOF'
APP_ENV: staging
DEMO_SECRET: lab-staging-secret-value-123
EOF
    (cd "$ROOT_DIR" && sops -e -i secrets.staging.enc.yaml)
    touch "${STATE_DIR}/.created_staging_enc"
  fi

  if [[ ! -f "${ROOT_DIR}/secrets.prod.enc.yaml" ]]; then
    cat > "${ROOT_DIR}/secrets.prod.enc.yaml" << 'EOF'
APP_ENV: prod
DEMO_SECRET: lab-prod-secret-value-987
EOF
    (cd "$ROOT_DIR" && sops -e -i secrets.prod.enc.yaml)
    touch "${STATE_DIR}/.created_prod_enc"
  fi

  # APP_PORT keeps the workflow defaults (staging 8081, prod 8080) in both topologies.
  cat > "${STATE_DIR}/.vars" << EOF
REGISTRY=localhost:5000
STAGING_VM_PORT=$(vm_port staging)
PROD_VM_PORT=$(vm_port prod)
STAGING_APP_URL=http://127.0.0.1:$(info_port staging)
PROD_APP_URL=http://127.0.0.1:$(info_port prod)
EOF

  echo "==> Levantando registry local y VMs simuladas (TOPOLOGY=${requested}, Docker rootless por entorno)..."
  lab_compose up -d --build
  for env_name in "${ENVS[@]}"; do
    wait_for_env "$env_name"
  done
  echo "==> Laboratorio listo. Ejecuta: make lab-demo"
}

cmd_demo() {
  cd "$ROOT_DIR"

  echo "==> Ejecutando pipeline completo (build -> deploy-staging -> deploy-prod) con act (TOPOLOGY=$(topology))..."
  run_act .github/workflows/deploy.yml push

  local env_name
  for env_name in "${ENVS[@]}"; do
    echo "==> Verificando ${env_name} (http://127.0.0.1:$(info_port "$env_name")/info):"
    curl -fsS "http://127.0.0.1:$(info_port "$env_name")/info" && echo
  done
}

cmd_rollback() {
  local env_name="${1:-}"
  local image_tag="${2:-}"
  if [[ ! "$env_name" =~ ^(staging|prod)$ || -z "$image_tag" ]]; then
    echo "Uso: $0 rollback <staging|prod> <image_tag>" >&2
    exit 1
  fi

  cd "$ROOT_DIR"
  run_act .github/workflows/rollback.yml workflow_dispatch -j rollback \
    --input "environment=${env_name}" \
    --input "image_tag=${image_tag}"

  echo "==> Estado tras rollback (${env_name}):"
  curl -fsS "http://127.0.0.1:$(info_port "$env_name")/info" && echo
}

cmd_status() {
  echo "TOPOLOGY=$(topology)"
  lab_compose ps
  local env_name
  for env_name in "${ENVS[@]}"; do
    echo "--- ${env_name} (/info) ---"
    curl -fsS "http://127.0.0.1:$(info_port "$env_name")/info" 2> /dev/null || echo "${env_name} no responde"
    echo
  done
}

cmd_down() {
  docker compose -f "$COMPOSE_FILE" --profile separate --profile single down -v --remove-orphans || true
  if [[ -f "${STATE_DIR}/.sops.yaml.orig" ]]; then
    mv "${STATE_DIR}/.sops.yaml.orig" "${ROOT_DIR}/.sops.yaml"
  fi
  if [[ -f "${STATE_DIR}/.created_staging_enc" ]]; then
    rm -f "${ROOT_DIR}/secrets.staging.enc.yaml"
  fi
  if [[ -f "${STATE_DIR}/.created_prod_enc" ]]; then
    rm -f "${ROOT_DIR}/secrets.prod.enc.yaml"
  fi
  rm -rf "$STATE_DIR"
  echo "==> Laboratorio detenido y archivos temporales restaurados."
}

case "${1:-}" in
  up) cmd_up ;;
  demo) cmd_demo ;;
  rollback)
    shift
    cmd_rollback "$@"
    ;;
  status) cmd_status ;;
  down) cmd_down ;;
  *)
    echo "Uso: $0 {up|demo|rollback <staging|prod> <image_tag>|status|down}" >&2
    exit 1
    ;;
esac
