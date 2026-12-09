#!/usr/bin/env bash
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="$ROOT_DIR/lab/state"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT

topology="separate"
[[ -f "$STATE_DIR/topology" ]] && topology="$(<"$STATE_DIR/topology")"
ssh_port=2221
[[ "$topology" == single ]] && ssh_port=2223

target=deploy-staging@127.0.0.1
opts=(-i "$STATE_DIR/ssh/staging" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
ssh_vm=(ssh "${opts[@]}" -p "$ssh_port" "$target")
scp_vm=(scp "${opts[@]}" -P "$ssh_port")
url=http://127.0.0.1:18081/info
before="$(curl -fsS --max-time 3 "$url")"
tag="$(jq -er '.version' <<< "$before")"
replacement="rollout-candidate-secret"
if jq -e --argjson len "${#replacement}" '.demo_secret_length == $len' <<< "$before" >/dev/null; then
  replacement+=x
fi

remote_docker() {
  "${ssh_vm[@]}" "DOCKER_HOST=\"unix:///run/user/\$(id -u)/docker.sock\" $1"
}

container_id() {
  remote_docker 'docker container ls --quiet --filter label=com.docker.compose.project=sops-demo-staging --filter label=com.docker.compose.service=app'
}

mount_secret() {
  local id
  id="$(container_id)"
  [[ -n "$id" ]] || return 1
  remote_docker "docker container inspect --format '{{range .Mounts}}{{if eq .Destination \"/run/secrets/app_secrets\"}}{{.Source}}{{end}}{{end}}' '$id'"
}

mount_identity() {
  local id
  id="$(container_id)"
  [[ -n "$id" ]] || return 1
  printf '%s %s\n' "$id" "$(mount_secret)"
}

release_dirs() {
  "${ssh_vm[@]}" 'printf "%s\n" /var/lib/sops-age-cd-demo/staging/.secrets.release.*'
}

original="$(mount_identity)"
original_secret="$(mount_secret)"
[[ "$original_secret" == /var/lib/sops-age-cd-demo/staging/.secrets.release.*/app_secrets ]] || {
  echo "Run make lab-demo with the current action before this test." >&2
  exit 1
}
original_releases="$(release_dirs)"

assert_original() {
  if [[ "$(mount_identity)" != "$original" || "$(release_dirs)" != "$original_releases" ]]; then
    echo "The failed rollout changed the previous container or left a new secret file behind." >&2
    exit 1
  fi
}

encrypt_candidate() {
  local recipient
  recipient="$(age-keygen -y "$STATE_DIR/staging.agekey")"
  printf 'APP_ENV: %s\nDEMO_SECRET: %s\n' "$1" "$replacement" |
    (cd "$scratch" && sops --encrypt --age "$recipient" --input-type yaml --output-type yaml /dev/stdin) > "$scratch/secrets.staging.enc.yaml"
}

deploy_candidate() {
  local deploy_dir
  deploy_dir="$("${ssh_vm[@]}" 'umask 077; mktemp -d .petrel-deploy.XXXXXXXX')" || return 1
  [[ "$deploy_dir" =~ ^\.petrel-deploy\.[a-zA-Z0-9]{8}$ ]] || return 1
  "${scp_vm[@]}" "$scratch/docker-compose.yml" "$scratch/secrets.staging.enc.yaml" "$target:$deploy_dir/" || return 1
  {
    printf 'unset SOPS_AGE_KEY GHCR_TOKEN\n'
    printf 'SOPS_AGE_KEY=%q\n' "$(<"$STATE_DIR/staging.agekey")"
    printf 'export APP_ENV=staging APP_PORT=8081 REGISTRY=localhost:5000 GITHUB_REPOSITORY=%q\n' "${LAB_REPO:-local/petrel}"
    printf 'export IMAGE_TAG=%q APP_VERSION=%q\n' "$tag" "$tag"
    printf 'DEPLOY_DIR=%q SECRETS_FILE=secrets.staging.enc.yaml GHCR_TOKEN=\n' "$deploy_dir"
    cat "$ROOT_DIR/.github/actions/deploy-vm/deploy.sh"
  } | "${ssh_vm[@]}" 'bash -s'
}

# 1. Wrong environment in decrypted secrets must be rejected before deployment.
cp "$ROOT_DIR/docker-compose.yml" "$scratch/docker-compose.yml"
encrypt_candidate prod
if output="$(deploy_candidate 2>&1)" || [[ "$output" != *'Decrypted secrets are not marked for the target environment (staging).'* ]]; then
  printf 'Expected the mismatched secrets file to be rejected before deployment.\n%s\n' "$output" >&2
  exit 1
fi
assert_original

# 2. Fail Compose validation after the new file is published, then restart the same old container.
encrypt_candidate staging
printf 'services: invalid\n' > "$scratch/docker-compose.yml"
if output="$(deploy_candidate 2>&1)" || [[ "$output" != *'services must be a mapping'* ]]; then
  printf 'Expected the deployment to reach Compose and fail validation.\n%s\n' "$output" >&2
  exit 1
fi
assert_original
cid="$(container_id)"
remote_docker "docker restart '$cid' >/dev/null"
restarted=false
for _ in {1..20}; do
  if after="$(curl -fsS --max-time 3 "$url" 2>/dev/null)"; then
    assert_original
    jq -e --argjson before "$before" '. == $before' <<< "$after" >/dev/null
    restarted=true
    break
  fi
  sleep 1
done
if [[ "$restarted" != true ]]; then
  echo "The previous container did not become ready after restart." >&2
  exit 1
fi

# 3. Replace the container with one that never serves /info; verify automatic rollback restores the last good release.
cp "$ROOT_DIR/docker-compose.yml" "$scratch/docker-compose.yml"
sed -i '/restart: unless-stopped/a\    command: ["node", "-e", "setInterval(() => {}, 1000)"]' "$scratch/docker-compose.yml"
if output="$(deploy_candidate 2>&1)" || [[ "$output" != *'is serving the last verified release.'* ]]; then
  printf 'Expected readiness to fail and trigger automatic rollback.\n%s\n' "$output" >&2
  exit 1
fi
after="$(curl -fsS --max-time 3 "$url")"
jq -e --argjson before "$before" '. == $before' <<< "$after" >/dev/null
if [[ "$(mount_secret)" != "$original_secret" || "$(release_dirs)" != "$original_releases" ]]; then
  echo "Automatic rollback did not restore the original secret mount or left candidate files behind." >&2
  exit 1
fi

echo "Wrong environment rejected, Compose failure preserved previous container, and readiness failure rolled back automatically."
