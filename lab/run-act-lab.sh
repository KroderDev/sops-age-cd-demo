#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAB_DIR="${ROOT_DIR}/lab"
STATE_DIR="${LAB_DIR}/state"
COMPOSE_FILE="${LAB_DIR}/docker-compose.lab.yml"

ACT_RUNNER_IMAGE="${ACT_RUNNER_IMAGE:-petrel-lab-toolbox:latest}"
LAB_REPO="${LAB_REPO:-local/petrel}"

resolve_act_cmd() {
  if command -v act >/dev/null 2>&1; then
    echo "act"
  elif command -v gh >/dev/null 2>&1 && gh extension list 2>/dev/null | grep -q 'act'; then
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
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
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
  git_ref="${LAB_GIT_REF:-$(git symbolic-ref -q HEAD 2>/dev/null || printf '%s' refs/heads/main)}"
  local -x VM_HOST=127.0.0.1 VM_USER=deploy
  local -x VM_SSH_KEY
  VM_SSH_KEY="$(<"${STATE_DIR}/ssh/id_ed25519")"

  # Pass only secret names on the command line. act reads their values from the environment.
  $act_bin "$@" -W "$workflow_dir/${workflow##*/}" -P "ubuntu-latest=${ACT_RUNNER_IMAGE}" --network host --pull=false \
    --action-cache-path "${STATE_DIR}/act-cache" \
    --env "GITHUB_REPOSITORY=${LAB_REPO}" --env "SHA_REF=${git_sha}" --env "GITHUB_REF=${git_ref}" \
    --env-file '' --secret-file '' \
    --secret VM_HOST --secret VM_USER --secret VM_SSH_KEY --secret 'GITHUB_TOKEN='
)

wait_for_vm() {
  local name="$1"
  local port="$2"
  local key="${STATE_DIR}/ssh/id_ed25519"
  echo "==> Esperando a que ${name} (puerto ${port}) tenga sshd y dockerd listos..."
  for _ in $(seq 1 30); do
    if ssh -i "$key" -p "$port" -o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no \
      "deploy@127.0.0.1" "docker info >/dev/null 2>&1" 2>/dev/null; then
      echo "==> ${name} listo."
      return 0
    fi
    sleep 2
  done
  echo "Timeout esperando a ${name}." >&2
  exit 1
}

cmd_up() {
  require_tools
  mkdir -p -m 700 "${STATE_DIR}"
  mkdir -p "${STATE_DIR}/ssh"

  if [[ ! -f "${STATE_DIR}/ssh/id_ed25519" ]]; then
    ssh-keygen -t ed25519 -N "" -f "${STATE_DIR}/ssh/id_ed25519" -C "petrel-act-lab" >/dev/null
  fi

  if [[ ! -f "${STATE_DIR}/staging.agekey" ]]; then
    age-keygen -o "${STATE_DIR}/staging.agekey" 2>/dev/null
  fi
  if [[ ! -f "${STATE_DIR}/prod.agekey" ]]; then
    age-keygen -o "${STATE_DIR}/prod.agekey" 2>/dev/null
  fi

  local pub_staging pub_prod
  pub_staging="$(grep -oE 'age1[a-z0-9]+' "${STATE_DIR}/staging.agekey")"
  pub_prod="$(grep -oE 'age1[a-z0-9]+' "${STATE_DIR}/prod.agekey")"

  if [[ ! -f "${STATE_DIR}/.sops.yaml.orig" ]]; then
    cp "${ROOT_DIR}/.sops.yaml" "${STATE_DIR}/.sops.yaml.orig"
  fi

  cat > "${ROOT_DIR}/.sops.yaml" <<EOF
creation_rules:
  - path_regex: ^secrets\.staging\.enc\.yaml$
    age: >-
      ${pub_staging}
  - path_regex: ^secrets\.prod\.enc\.yaml$
    age: >-
      ${pub_prod}
EOF

  if [[ ! -f "${ROOT_DIR}/secrets.staging.enc.yaml" ]]; then
    cat > "${ROOT_DIR}/secrets.staging.enc.yaml" <<'EOF'
APP_ENV: staging
DEMO_SECRET: lab-staging-secret-value-123
EOF
    (cd "$ROOT_DIR" && sops -e -i secrets.staging.enc.yaml)
    touch "${STATE_DIR}/.created_staging_enc"
  fi

  if [[ ! -f "${ROOT_DIR}/secrets.prod.enc.yaml" ]]; then
    cat > "${ROOT_DIR}/secrets.prod.enc.yaml" <<'EOF'
APP_ENV: prod
DEMO_SECRET: lab-prod-secret-value-987
EOF
    (cd "$ROOT_DIR" && sops -e -i secrets.prod.enc.yaml)
    touch "${STATE_DIR}/.created_prod_enc"
  fi

  cat > "${STATE_DIR}/.vars.all" <<'EOF'
REGISTRY=localhost:5000
STAGING_VM_PORT=2221
PROD_VM_PORT=2222
EOF

  cat > "${STATE_DIR}/.vars.staging" <<'EOF'
REGISTRY=localhost:5000
VM_PORT=2221
EOF

  cat > "${STATE_DIR}/.vars.prod" <<'EOF'
REGISTRY=localhost:5000
VM_PORT=2222
EOF

  echo "==> Levantando registry local y VMs simuladas (DinD + SSH + SOPS)..."
  docker compose -f "$COMPOSE_FILE" up -d --build
  wait_for_vm "vm-staging" 2221
  wait_for_vm "vm-prod" 2222
  echo "==> Laboratorio listo. Ejecuta: bash lab/run-act-lab.sh demo"
}

cmd_demo() {
  local -x STAGING_SOPS_AGE_KEY PROD_SOPS_AGE_KEY
  STAGING_SOPS_AGE_KEY="$(<"${STATE_DIR}/staging.agekey")"
  PROD_SOPS_AGE_KEY="$(<"${STATE_DIR}/prod.agekey")"

  cd "$ROOT_DIR"

  echo "==> Ejecutando pipeline completo (build -> deploy-staging -> deploy-prod) con act..."
  run_act .github/workflows/deploy.yml push \
    --var-file "${STATE_DIR}/.vars.all" \
    --secret STAGING_SOPS_AGE_KEY --secret PROD_SOPS_AGE_KEY

  echo "==> Verificando staging (http://127.0.0.1:18081/info):"
  curl -fsS http://127.0.0.1:18081/info && echo

  echo "==> Verificando prod (http://127.0.0.1:18082/info):"
  curl -fsS http://127.0.0.1:18082/info && echo
}

cmd_rollback() {
  local env_name="${1:-}"
  local image_tag="${2:-}"
  if [[ ! "$env_name" =~ ^(staging|prod)$ || -z "$image_tag" ]]; then
    echo "Uso: $0 rollback <staging|prod> <image_tag>" >&2
    exit 1
  fi

  local -x SOPS_AGE_KEY
  SOPS_AGE_KEY="$(<"${STATE_DIR}/${env_name}.agekey")"
  cd "$ROOT_DIR"

  run_act .github/workflows/rollback.yml workflow_dispatch -j rollback \
    --input "environment=${env_name}" \
    --input "image_tag=${image_tag}" \
    --var-file "${STATE_DIR}/.vars.${env_name}" \
    --secret SOPS_AGE_KEY

  local port=18081
  [[ "$env_name" == "prod" ]] && port=18082
  echo "==> Estado tras rollback (${env_name}):"
  curl -fsS "http://127.0.0.1:${port}/info" && echo
}

cmd_status() {
  docker compose -f "$COMPOSE_FILE" ps
  echo "--- staging (/info) ---"
  curl -fsS http://127.0.0.1:18081/info 2>/dev/null || echo "staging no responde"
  echo
  echo "--- prod (/info) ---"
  curl -fsS http://127.0.0.1:18082/info 2>/dev/null || echo "prod no responde"
  echo
}

cmd_down() {
  docker compose -f "$COMPOSE_FILE" down -v || true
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
  rollback) shift; cmd_rollback "$@" ;;
  status) cmd_status ;;
  down) cmd_down ;;
  *)
    echo "Uso: $0 {up|demo|rollback <staging|prod> <image_tag>|status|down}" >&2
    exit 1
    ;;
esac
