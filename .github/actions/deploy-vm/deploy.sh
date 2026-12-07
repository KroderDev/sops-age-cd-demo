#!/usr/bin/env bash
set -euo pipefail
umask 077

DEPLOY_DIR="$HOME/$DEPLOY_DIR"
SECRETS_DIR="/var/lib/sops-age-cd-demo"
RELEASE_DIR=""
SECRETS_TMP=""
REGISTRY_LOGGED_IN=false
COMPOSE_ATTEMPTED=false
ROLLOUT_VERIFIED=false

prune_unmounted_secrets() {
  local container_ids mounts="" release_dir source
  local -a ids
  # Stopped containers can still be restarted. If inspection fails, leave the files alone.
  container_ids="$(docker container ls --all --quiet)" || return 1
  if [[ -n "$container_ids" ]]; then
    mapfile -t ids <<< "$container_ids"
    mounts="$(docker container inspect --format '{{range .Mounts}}{{println .Source}}{{end}}' "${ids[@]}")" || return 1
  fi

  for release_dir in "$@"; do
    [[ -d "$release_dir" && ! -L "$release_dir" ]] || continue
    source="$release_dir/app_secrets"
    if [[ $'\n'"$mounts"$'\n' != *$'\n'"$source"$'\n'* ]]; then
      rm -rf -- "$release_dir" || return 1
    fi
  done
}

cleanup() {
  unset SOPS_AGE_KEY GHCR_TOKEN
  if [[ -n "$SECRETS_TMP" ]]; then
    rm -f -- "$SECRETS_TMP"
  fi
  if [[ "$ROLLOUT_VERIFIED" == true ]]; then
    prune_unmounted_secrets "$SECRETS_DIR"/.secrets.release.???????? ||
      echo "Could not prune unused secret files; leaving them in place." >&2
  elif [[ "$COMPOSE_ATTEMPTED" == true ]]; then
    # A failed up can leave a candidate container behind. Keep its file if it is mounted,
    # and preserve all previous releases until a rollout passes readiness.
    prune_unmounted_secrets "$RELEASE_DIR" ||
      echo "Could not verify whether the candidate secret is mounted; leaving it in place." >&2
  elif [[ -n "$RELEASE_DIR" ]]; then
    rm -rf -- "$RELEASE_DIR"
  fi
  rm -rf -- "$DEPLOY_DIR"
  if [[ "$REGISTRY_LOGGED_IN" == true ]]; then
    docker logout "$REGISTRY" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

if [[ ! -d "$SECRETS_DIR" || ! -w "$SECRETS_DIR" ]]; then
  echo "Directory ${SECRETS_DIR} is unavailable to $(id -un). Provision the VM with scripts/setup-vm.sh." >&2
  exit 1
fi

# Hold the lock through publication, recreation, readiness verification and cleanup.
exec 9>"${SECRETS_DIR}/.deploy.lock"
if ! flock -n 9; then
  echo "Another deployment is already running on this VM. Retry after it finishes." >&2
  exit 1
fi

if [[ "$REGISTRY" == "ghcr.io" && -n "$GHCR_TOKEN" ]]; then
  printf '%s' "$GHCR_TOKEN" | docker login "$REGISTRY" -u "$GHCR_USER" --password-stdin >&2
  REGISTRY_LOGGED_IN=true
fi
unset GHCR_TOKEN

IMAGE="${REGISTRY}/${GITHUB_REPOSITORY}:${IMAGE_TAG}"
docker pull "$IMAGE" >&2
CONTRACT="$(docker image inspect --format '{{ index .Config.Labels "io.petrel.secrets-contract" }}' "$IMAGE")"
if [[ "$CONTRACT" != file-json-v1 ]]; then
  echo "Image ${IMAGE} does not support mounted JSON secrets. Select a compatible image tag." >&2
  exit 1
fi

# Give each rollout its own path. Restarting a previous container must reopen its
# original secret file even if Compose fails after the candidate file is published.
RELEASE_DIR="$(mktemp -d "${SECRETS_DIR}/.secrets.release.XXXXXXXX")"
SECRETS_TMP="$RELEASE_DIR/app_secrets.tmp"
SOPS_AGE_KEY="$SOPS_AGE_KEY" sops --decrypt --output-type json "$DEPLOY_DIR/$SECRETS_FILE" > "$SECRETS_TMP"
unset SOPS_AGE_KEY
if ! jq -e 'type == "object" and (.DEMO_SECRET | type == "string" and length > 0) and all(.[]; type == "string")' \
  "$SECRETS_TMP" >/dev/null 2>&1; then
  echo "Invalid decrypted secrets: expected a JSON object with string values and a non-empty DEMO_SECRET." >&2
  exit 1
fi
if ! jq -e --arg env "$APP_ENV" '(.APP_ENV // $env) == $env' "$SECRETS_TMP" >/dev/null 2>&1; then
  echo "Decrypted secrets are not marked for the target environment (${APP_ENV})." >&2
  exit 1
fi

chmod 0400 "$SECRETS_TMP"
if [[ "$(id -u)" -eq 0 ]]; then
  export APP_UID=10001
  export APP_GID=10001
  chown "$APP_UID:$APP_GID" "$SECRETS_TMP"
else
  export APP_UID="$(id -u)"
  export APP_GID="$(id -g)"
fi
export SECRETS_FILE_PATH="$RELEASE_DIR/app_secrets"
mv -- "$SECRETS_TMP" "$SECRETS_FILE_PATH"
SECRETS_TMP=""

mkdir -p "$HOME/app"
cd "$HOME/app"
cp "$DEPLOY_DIR/docker-compose.yml" "$RELEASE_DIR/docker-compose.yml"
COMPOSE=(docker compose --project-directory "$PWD" --file "$RELEASE_DIR/docker-compose.yml")
COMPOSE_ATTEMPTED=true
"${COMPOSE[@]}" up -d --remove-orphans --force-recreate --pull never >&2

for attempt in $(seq 1 15); do
  if INFO="$(curl -fsS --max-time 3 http://127.0.0.1:8080/info 2>/dev/null)" &&
    jq -e --arg version "$IMAGE_TAG" --arg env "$APP_ENV" \
      '.version == $version and .environment == $env and .demo_secret_loaded == true' <<< "$INFO" >/dev/null 2>&1; then
    cp "$DEPLOY_DIR/docker-compose.yml" "$DEPLOY_DIR/$SECRETS_FILE" .
    echo "Version, environment and secret readiness verified on attempt ${attempt}." >&2
    jq -c '{environment, version, demo_secret_loaded}' <<< "$INFO"
    ROLLOUT_VERIFIED=true
    exit 0
  fi
  sleep 2
done

echo "Service did not report the expected version, environment and loaded secret after deployment." >&2
"${COMPOSE[@]}" logs --tail=50 >&2
exit 1
