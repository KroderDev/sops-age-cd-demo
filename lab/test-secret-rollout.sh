#!/usr/bin/env bash
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="$ROOT_DIR/lab/state"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT

target=deploy@127.0.0.1
opts=(-i "$STATE_DIR/ssh/id_ed25519" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new)
ssh_vm=(ssh "${opts[@]}" -p 2221 "$target")
scp_vm=(scp "${opts[@]}" -P 2221)
url=http://127.0.0.1:18081/info
before="$(curl -fsS --max-time 3 "$url")"
tag="$(jq -er '.version' <<< "$before")"
replacement="rollout-candidate-secret"
if jq -e --argjson len "${#replacement}" '.demo_secret_length == $len' <<< "$before" >/dev/null; then
  replacement+=x
fi

mount_identity() {
  "${ssh_vm[@]}" 'docker container inspect --format '\''{{.Id}} {{range .Mounts}}{{if eq .Destination "/run/secrets/app_secrets"}}{{.Source}}{{end}}{{end}}'\'' sops-demo-app'
}
release_dirs() {
  "${ssh_vm[@]}" 'printf "%s\n" /var/lib/sops-age-cd-demo/.secrets.release.*'
}
original="$(mount_identity)"
[[ "$original" == *" /var/lib/sops-age-cd-demo/.secrets.release."*"/app_secrets" ]] || {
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
    printf 'export APP_ENV=staging REGISTRY=localhost:5000 GITHUB_REPOSITORY=%q\n' "${LAB_REPO:-local/petrel}"
    printf 'export IMAGE_TAG=%q APP_VERSION=%q\n' "$tag" "$tag"
    printf 'DEPLOY_DIR=%q SECRETS_FILE=secrets.staging.enc.yaml GHCR_TOKEN=\n' "$deploy_dir"
    cat "$ROOT_DIR/.github/actions/deploy-vm/deploy.sh"
  } | "${ssh_vm[@]}" 'bash -s'
}

cp "$ROOT_DIR/docker-compose.yml" "$scratch/docker-compose.yml"
encrypt_candidate prod
if output="$(deploy_candidate 2>&1)" || [[ "$output" != *'Decrypted secrets are not marked for the target environment (staging).'* ]]; then
  printf 'Expected the mismatched secrets file to be rejected before deployment.\n%s\n' "$output" >&2
  exit 1
fi
assert_original

# Fail Compose validation after the new file is published, then restart the same old container.
encrypt_candidate staging
printf 'services: invalid\n' > "$scratch/docker-compose.yml"
if output="$(deploy_candidate 2>&1)" || [[ "$output" != *'services must be a mapping'* ]]; then
  printf 'Expected the deployment to reach Compose and fail validation.\n%s\n' "$output" >&2
  exit 1
fi
assert_original
"${ssh_vm[@]}" 'docker restart sops-demo-app >/dev/null'
for attempt in {1..20}; do
  if after="$(curl -fsS --max-time 3 "$url" 2>/dev/null)"; then
    assert_original
    jq -e --argjson before "$before" '. == $before' <<< "$after" >/dev/null
    echo "Wrong environment rejected; previous container restarted with its original secret after a failed rollout."
    exit 0
  fi
  sleep 1
done

echo "The previous container did not become ready after restart." >&2
exit 1
