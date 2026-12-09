#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="$ROOT_DIR/lab/state"

topology=""
[[ -f "$STATE_DIR/topology" ]] && topology="$(<"$STATE_DIR/topology")"
if [[ "$topology" != single ]]; then
  echo "This test verifies two environments sharing one VM. Start the lab with: make lab-up TOPOLOGY=single && make lab-demo" >&2
  exit 1
fi

ssh_as() {
  local env_name="$1" key_env="$2"
  shift 2
  ssh -i "$STATE_DIR/ssh/${key_env}" -p 2223 \
    -o BatchMode=yes -o ConnectTimeout=5 \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    "deploy-${env_name}@127.0.0.1" "$@"
}

# 1. Both environments are up on the same VM with their own env and loaded secret.
staging_info="$(curl -fsS --max-time 3 http://127.0.0.1:18081/info)"
prod_info="$(curl -fsS --max-time 3 http://127.0.0.1:18082/info)"
jq -e '.environment == "staging" and .demo_secret_loaded == true' <<< "$staging_info" >/dev/null
jq -e '.environment == "prod" and .demo_secret_loaded == true' <<< "$prod_info" >/dev/null

# 2. Each SSH key is rejected by the other environment's user.
if ssh_as prod staging 'true' 2>/dev/null; then
  echo "FAIL: staging SSH key was accepted by deploy-prod." >&2
  exit 1
fi
if ssh_as staging prod 'true' 2>/dev/null; then
  echo "FAIL: prod SSH key was accepted by deploy-staging." >&2
  exit 1
fi

staging_uid="$(ssh_as staging staging 'id -u')"
prod_uid="$(ssh_as prod prod 'id -u')"
[[ "$staging_uid" != "$prod_uid" ]] || {
  echo "FAIL: staging and prod share the same UID (${staging_uid})." >&2
  exit 1
}

check_isolation() {
  local env_name="$1" other_env="$2" other_uid="$3"

  # Not in docker group, and running rootless.
  local groups sec
  groups="$(ssh_as "$env_name" "$env_name" 'id -nG')"
  if [[ " $groups " == *" docker "* ]]; then
    echo "FAIL: deploy-${env_name} belongs to the docker group." >&2
    exit 1
  fi
  # shellcheck disable=SC2016
  sec="$(ssh_as "$env_name" "$env_name" 'DOCKER_HOST="unix:///run/user/$(id -u)/docker.sock" docker info --format "{{json .SecurityOptions}}"')"
  if [[ "$sec" != *name=rootless* ]]; then
    echo "FAIL: deploy-${env_name} is not using a rootless Docker daemon." >&2
    exit 1
  fi

  # Cannot read the other environment's secrets directory or home directory.
  if ssh_as "$env_name" "$env_name" "ls /var/lib/sops-age-cd-demo/${other_env}" >/dev/null 2>&1; then
    echo "FAIL: deploy-${env_name} could read /var/lib/sops-age-cd-demo/${other_env}." >&2
    exit 1
  fi
  if ssh_as "$env_name" "$env_name" "ls /home/deploy-${other_env}" >/dev/null 2>&1; then
    echo "FAIL: deploy-${env_name} could read /home/deploy-${other_env}." >&2
    exit 1
  fi

  # Cannot connect to the other environment's Docker socket.
  if ssh_as "$env_name" "$env_name" "DOCKER_HOST=unix:///run/user/${other_uid}/docker.sock docker ps" >/dev/null 2>&1; then
    echo "FAIL: deploy-${env_name} could access deploy-${other_env}'s Docker daemon." >&2
    exit 1
  fi

  # Own daemon sees only its own project's containers.
  local projects
  # shellcheck disable=SC2016
  projects="$(ssh_as "$env_name" "$env_name" 'DOCKER_HOST="unix:///run/user/$(id -u)/docker.sock" docker ps -a --format "{{.Label \"com.docker.compose.project\"}}"')"
  if [[ "$projects" != *"sops-demo-${env_name}"* ]]; then
    echo "FAIL: deploy-${env_name} does not see its own container." >&2
    exit 1
  fi
  if [[ "$projects" == *"sops-demo-${other_env}"* ]]; then
    echo "FAIL: deploy-${env_name} can see sops-demo-${other_env} containers." >&2
    exit 1
  fi
}

check_isolation staging prod "$prod_uid"
check_isolation prod staging "$staging_uid"

echo "Single-VM isolation verified: separate users, SSH keys, secrets directories, and rootless Docker daemons."
