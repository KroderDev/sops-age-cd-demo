#!/usr/bin/env bash
set -euo pipefail
umask 077

# Everything on the host is scoped by APP_ENV, so staging and prod can share a VM
# (one Linux user + rootless Docker daemon per environment) or live on separate VMs.
if [[ ! "${APP_ENV:-}" =~ ^(staging|prod)$ ]]; then
  echo "Invalid APP_ENV '${APP_ENV:-}'." >&2
  exit 1
fi
if [[ ! "${APP_PORT:-}" =~ ^[0-9]+$ ]] || ((APP_PORT < 1024 || APP_PORT > 65535)); then
  echo "Invalid APP_PORT '${APP_PORT:-}'. Expected an unprivileged port (1024-65535)." >&2
  exit 1
fi

DEPLOY_DIR="$HOME/$DEPLOY_DIR"
SECRETS_DIR="/var/lib/sops-age-cd-demo/${APP_ENV}"
APP_DIR="$HOME/app/${APP_ENV}"
STATE_FILE="$APP_DIR/last-good.env"
PROJECT="sops-demo-${APP_ENV}"
# UID/GID of the image's non-root user (see Dockerfile).
export APP_UID=10001 APP_GID=10001
RELEASE_DIR=""
SECRETS_TMP=""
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
  # Registry credentials live in DEPLOY_DIR/.docker and are removed with it.
  rm -rf -- "$DEPLOY_DIR"
}
trap cleanup EXIT

# Non-interactive SSH sessions do not load the user's profile, so point the CLI at
# the per-user rootless daemon explicitly. A shared rootful daemon would let one
# environment inspect or control the other's containers.
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [[ -z "${DOCKER_HOST:-}" && -S "$RUNTIME_DIR/docker.sock" ]]; then
  export DOCKER_HOST="unix://$RUNTIME_DIR/docker.sock"
fi
if [[ " $(id -nG) " == *" docker "* ]]; then
  echo "User $(id -un) belongs to the 'docker' group, which grants root on the host and breaks environment isolation. Provision the VM with scripts/setup-vm.sh." >&2
  exit 1
fi
if ! SECURITY_OPTIONS="$(docker info --format '{{json .SecurityOptions}}' 2>/dev/null)" ||
  [[ "$SECURITY_OPTIONS" != *name=rootless* ]]; then
  echo "No rootless Docker daemon is available for $(id -un). Provision the VM with scripts/setup-vm.sh." >&2
  exit 1
fi

if [[ ! -d "$SECRETS_DIR" || -L "$SECRETS_DIR" || ! -O "$SECRETS_DIR" || ! -w "$SECRETS_DIR" ]]; then
  echo "Directory ${SECRETS_DIR} must exist and belong to $(id -un). Check that the ${APP_ENV} credentials target the ${APP_ENV} user, or provision the VM with scripts/setup-vm.sh." >&2
  exit 1
fi

# Hold the lock through publication, recreation, readiness verification and cleanup.
# The lock is per environment: staging and prod deployments on a shared VM do not block each other.
exec 9>"${SECRETS_DIR}/.deploy.lock"
if ! flock -n 9; then
  echo "Another ${APP_ENV} deployment is already running on this host. Retry after it finishes." >&2
  exit 1
fi

export DOCKER_CONFIG="$DEPLOY_DIR/.docker"
if [[ "$REGISTRY" == "ghcr.io" && -n "$GHCR_TOKEN" ]]; then
  printf '%s' "$GHCR_TOKEN" | docker login "$REGISTRY" -u "$GHCR_USER" --password-stdin >&2
fi
unset GHCR_TOKEN

if [[ -n "${IMAGE_DIGEST:-}" ]]; then
  if [[ ! "$IMAGE_DIGEST" =~ ^sha256:[a-f0-9]{64}$ ]]; then
    echo "Invalid IMAGE_DIGEST '${IMAGE_DIGEST}'." >&2
    exit 1
  fi
  # Pull by digest so every environment runs exactly the bytes that were built and tested.
  IMAGE="${REGISTRY}/${GITHUB_REPOSITORY}@${IMAGE_DIGEST}"
else
  IMAGE="${REGISTRY}/${GITHUB_REPOSITORY}:${IMAGE_TAG}"
fi
export IMAGE_REF="$IMAGE"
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
# In rootless mode the container UID 10001 maps to a subordinate UID of this user.
# Hand the file to that UID from inside the user namespace (only CAP_CHOWN, no network).
docker run --rm --network none --user 0:0 --cap-drop ALL --cap-add CHOWN \
  --security-opt no-new-privileges --entrypoint chown \
  --volume "$RELEASE_DIR:/release" "$IMAGE" "$APP_UID:$APP_GID" /release/app_secrets.tmp >&2
export SECRETS_FILE_PATH="$RELEASE_DIR/app_secrets"
mv -- "$SECRETS_TMP" "$SECRETS_FILE_PATH"
SECRETS_TMP=""
cp "$DEPLOY_DIR/docker-compose.yml" "$RELEASE_DIR/docker-compose.yml"

mkdir -p "$APP_DIR"
cd "$APP_DIR"

compose() {
  docker compose --project-name "$PROJECT" --project-directory "$APP_DIR" --file "$1" "${@:2}"
}

# Print /info once the service reports the expected version, environment and loaded secret.
wait_ready() {
  local version="$1" info attempt
  for attempt in $(seq 1 15); do
    if info="$(curl -fsS --max-time 3 "http://127.0.0.1:${APP_PORT}/info" 2>/dev/null)" &&
      jq -e --arg version "$version" --arg env "$APP_ENV" \
        '.version == $version and .environment == $env and .demo_secret_loaded == true' <<< "$info" >/dev/null 2>&1; then
      echo "Version ${version}, environment and secret readiness verified on attempt ${attempt}." >&2
      jq -c '{environment, version, demo_secret_loaded}' <<< "$info"
      return 0
    fi
    sleep 2
  done
  return 1
}

# Secret file mounted by the running app container of this environment, if any.
running_release_secret() {
  local id
  id="$(docker container ls --quiet --filter "label=com.docker.compose.project=${PROJECT}" \
    --filter label=com.docker.compose.service=app)" || return 1
  [[ -n "$id" ]] || return 0
  docker container inspect --format \
    '{{range .Mounts}}{{if eq .Destination "/run/secrets/app_secrets"}}{{.Source}}{{end}}{{end}}' "$id"
}

# Restore the last release that passed readiness, reusing its own Compose file and secret file.
rollback_to_last_good() {
  local key value last_ref="" last_tag="" last_release=""
  if [[ ! -f "$STATE_FILE" ]]; then
    echo "No previous verified ${APP_ENV} release to restore automatically." >&2
    return 1
  fi
  while IFS='=' read -r key value; do
    case "$key" in
      IMAGE_REF) last_ref="$value" ;;
      IMAGE_TAG) last_tag="$value" ;;
      RELEASE_DIR) last_release="$value" ;;
    esac
  done < "$STATE_FILE"

  if [[ "$(running_release_secret)" == "$last_release/app_secrets" ]]; then
    echo "The previous ${APP_ENV} release (${last_tag}) is still running; nothing to restore." >&2
    return 0
  fi
  if [[ ! "$last_release" =~ ^${SECRETS_DIR}/\.secrets\.release\.[a-zA-Z0-9]{8}$ ||
    ! -e "$last_release/app_secrets" || ! -f "$last_release/docker-compose.yml" ]]; then
    echo "The previous ${APP_ENV} release files are missing; roll back manually." >&2
    return 1
  fi

  echo "Rolling ${APP_ENV} back to the last verified release (${last_tag})..." >&2
  IMAGE_REF="$last_ref" IMAGE_TAG="$last_tag" APP_VERSION="$last_tag" \
    SECRETS_FILE_PATH="$last_release/app_secrets" \
    compose "$last_release/docker-compose.yml" up -d --remove-orphans --force-recreate --pull missing >&2 &&
    wait_ready "$last_tag" >/dev/null
}

COMPOSE_ATTEMPTED=true
if compose "$RELEASE_DIR/docker-compose.yml" up -d --remove-orphans --force-recreate --pull never >&2 &&
  INFO="$(wait_ready "$IMAGE_TAG")"; then
  cp "$DEPLOY_DIR/docker-compose.yml" "$DEPLOY_DIR/$SECRETS_FILE" .
  printf 'IMAGE_REF=%s\nIMAGE_TAG=%s\nRELEASE_DIR=%s\n' "$IMAGE_REF" "$IMAGE_TAG" "$RELEASE_DIR" > "$STATE_FILE.tmp"
  mv -- "$STATE_FILE.tmp" "$STATE_FILE"
  ROLLOUT_VERIFIED=true
  printf '%s\n' "$INFO"
  exit 0
fi

echo "Service did not report the expected version, environment and loaded secret after deployment." >&2
compose "$RELEASE_DIR/docker-compose.yml" logs --tail=50 >&2 || true
if rollback_to_last_good; then
  echo "Deployment of ${IMAGE_TAG} failed; ${APP_ENV} is serving the last verified release." >&2
else
  echo "Deployment of ${IMAGE_TAG} failed and the automatic rollback did not complete." >&2
fi
exit 1
