#!/usr/bin/env bash
set -euo pipefail

# Provisiona una VM Ubuntu para uno o más entornos aislados entre sí.
# Cada entorno recibe su propio usuario Linux, su daemon Docker rootless y su
# directorio de secretos, de modo que la misma VM puede alojar staging y prod
# (o solo uno de ellos cuando se usan VMs separadas).
#
# Uso:
#   sudo ENVS="staging prod" bash scripts/setup-vm.sh   # una VM para ambos entornos
#   sudo ENVS="staging" bash scripts/setup-vm.sh        # VM dedicada a staging
#   sudo ENVS="prod" bash scripts/setup-vm.sh           # VM dedicada a prod
#
# Variables opcionales:
#   USER_PREFIX              Prefijo de los usuarios (por defecto "deploy-": deploy-staging, deploy-prod).
#   STAGING_SSH_PUBKEY       Clave pública SSH del pipeline para staging (se instala con "restrict").
#   PROD_SSH_PUBKEY          Clave pública SSH del pipeline para prod.
#   DISABLE_ROOTFUL_DOCKER   1 (por defecto) desactiva el daemon Docker con privilegios de root.

SOPS_VERSION="${SOPS_VERSION:-v3.9.4}"
ENVS="${ENVS:-staging prod}"
USER_PREFIX="${USER_PREFIX:-deploy-}"
DISABLE_ROOTFUL_DOCKER="${DISABLE_ROOTFUL_DOCKER:-1}"
SECRETS_BASE="/var/lib/sops-age-cd-demo"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Este script debe ejecutarse con sudo o como root." >&2
  exit 1
fi

read -r -a ENV_LIST <<< "$ENVS"
if [[ "${#ENV_LIST[@]}" -eq 0 ]]; then
  echo "ENVS no puede estar vacío." >&2
  exit 1
fi
for env_name in "${ENV_LIST[@]}"; do
  if [[ ! "$env_name" =~ ^(staging|prod)$ ]]; then
    echo "Entorno no soportado en ENVS: '${env_name}'. Valores válidos: staging, prod." >&2
    exit 1
  fi
done
if [[ ! "$USER_PREFIX" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
  echo "USER_PREFIX inválido: '${USER_PREFIX}'." >&2
  exit 1
fi

echo "==> Instalando dependencias base..."
apt-get update -y
apt-get install -y ca-certificates curl gnupg jq util-linux uidmap dbus-user-session slirp4netns

echo "==> Configurando repositorio oficial de Docker..."
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

# shellcheck disable=SC1091
. /etc/os-release
echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
  ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list

echo "==> Instalando Docker Engine, Compose plugin y extras rootless..."
apt-get update -y
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras

if [[ "$DISABLE_ROOTFUL_DOCKER" == "1" ]]; then
  # Quien acceda al socket del daemon root controla todos los contenedores de la VM.
  legacy_containers="$(docker ps -a --format '{{.Names}}' 2>/dev/null || true)"
  if grep -qx sops-demo-app <<< "$legacy_containers"; then
    echo "    Aviso: el contenedor 'sops-demo-app' de la versión anterior seguirá ocupando su puerto hasta que lo elimines:"
    echo "      sudo docker rm -f sops-demo-app"
  fi
  systemctl disable --now docker.service docker.socket
  echo "==> Daemon Docker rootful desactivado; cada entorno usará su propio daemon rootless."
fi

# Ubuntu 23.10+ restringe los user namespaces sin privilegios mediante AppArmor.
if [[ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)" == "1" ]]; then
  echo "==> Permitiendo user namespaces para rootlesskit (AppArmor)..."
  cat > /etc/apparmor.d/usr.bin.rootlesskit <<'EOF'
abi <abi/4.0>,
include <tunables/global>

"/usr/bin/rootlesskit" flags=(unconfined) {
  userns,

  include if exists <local/usr.bin.rootlesskit>
}
EOF
  systemctl restart apparmor.service
fi

# Delegar los controladores de cgroup v2 a las sesiones de usuario para que
# mem_limit, cpus y pids_limit de Compose se apliquen también en modo rootless.
install -d -m 0755 /etc/systemd/system/user@.service.d
cat > /etc/systemd/system/user@.service.d/delegate.conf <<'EOF'
[Service]
Delegate=cpu cpuset io memory pids
EOF
systemctl daemon-reload

# El directorio base solo permite atravesar; cada entorno tiene su subdirectorio privado.
install -d -m 0711 -o root -g root "$SECRETS_BASE"
if compgen -G "${SECRETS_BASE}/.secrets*" > /dev/null; then
  echo "    Aviso: ${SECRETS_BASE} contiene archivos de secretos del esquema anterior. Elimínalos cuando migres: sudo rm -rf ${SECRETS_BASE}/.secrets*"
fi

ensure_subids() {
  local user="$1" file
  for file in /etc/subuid /etc/subgid; do
    if ! grep -q "^${user}:" "$file" 2>/dev/null; then
      local start
      start="$(awk -F: 'BEGIN { max = 100000 } { end = $2 + $3; if (end > max) max = end } END { print max }' "$file" 2>/dev/null || echo 100000)"
      echo "${user}:${start}:65536" >> "$file"
    fi
  done
}

run_as_user() {
  local user="$1" uid="$2"
  shift 2
  sudo -u "$user" -H env XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" "$@"
}

for env_name in "${ENV_LIST[@]}"; do
  user="${USER_PREFIX}${env_name}"
  echo "==> Configurando entorno '${env_name}' (usuario ${user})..."

  if ! id "$user" > /dev/null 2>&1; then
    useradd --create-home --shell /bin/bash --user-group "$user"
    passwd --lock "$user" > /dev/null
  fi
  if [[ " $(id -nG "$user") " == *" docker "* ]]; then
    gpasswd --delete "$user" docker > /dev/null
    echo "    ${user} retirado del grupo 'docker' (equivale a root en la VM)."
  fi
  ensure_subids "$user"
  uid="$(id -u "$user")"
  gid="$(id -g "$user")"
  home="$(getent passwd "$user" | cut -d: -f6)"
  chmod 0700 "$home"

  install -d -m 0700 -o "$uid" -g "$gid" "${SECRETS_BASE}/${env_name}"

  # Clave SSH del pipeline: sin TTY, reenvíos ni agente.
  pubkey_var="${env_name^^}_SSH_PUBKEY"
  if [[ -n "${!pubkey_var:-}" ]]; then
    install -d -m 0700 -o "$uid" -g "$gid" "$home/.ssh"
    auth_file="$home/.ssh/authorized_keys"
    touch "$auth_file"
    if ! grep -qF "${!pubkey_var}" "$auth_file"; then
      printf 'restrict %s\n' "${!pubkey_var}" >> "$auth_file"
    fi
    chown "$uid:$gid" "$auth_file"
    chmod 0600 "$auth_file"
  fi

  # Daemon rootless por usuario, gestionado por systemd --user y activo sin sesión abierta.
  loginctl enable-linger "$user"
  for _ in $(seq 1 30); do
    [[ -S "/run/user/${uid}/bus" ]] && break
    sleep 1
  done
  setuptool_args=(install)
  [[ "$DISABLE_ROOTFUL_DOCKER" == "1" ]] || setuptool_args+=(--force)
  run_as_user "$user" "$uid" dockerd-rootless-setuptool.sh "${setuptool_args[@]}" > /dev/null
  run_as_user "$user" "$uid" systemctl --user enable --now docker.service
  security_options="$(run_as_user "$user" "$uid" env DOCKER_HOST="unix:///run/user/${uid}/docker.sock" \
    docker info --format '{{json .SecurityOptions}}' 2>/dev/null || true)"
  if [[ "$security_options" != *name=rootless* ]]; then
    echo "El daemon rootless de ${user} no respondió." >&2
    exit 1
  fi
  echo "    Daemon rootless activo en unix:///run/user/${uid}/docker.sock"
  echo "    Directorio de secretos: ${SECRETS_BASE}/${env_name} (0700, ${user})"
  if [[ -z "${!pubkey_var:-}" ]]; then
    echo "    Pendiente: agrega la clave pública del pipeline en ${home}/.ssh/authorized_keys (o reejecuta con ${pubkey_var})."
  fi
done

ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
  amd64|arm64) ;;
  *)
    echo "Arquitectura no soportada para SOPS: $ARCH" >&2
    exit 1
    ;;
esac

echo "==> Instalando SOPS ${SOPS_VERSION} (${ARCH})..."
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

SOPS_BIN="sops-${SOPS_VERSION}.linux.${ARCH}"
SOPS_BASE_URL="https://github.com/getsops/sops/releases/download/${SOPS_VERSION}"

curl -fsSL "${SOPS_BASE_URL}/${SOPS_BIN}" -o "${TMP_DIR}/${SOPS_BIN}"
curl -fsSL "${SOPS_BASE_URL}/sops-${SOPS_VERSION}.checksums.txt" -o "${TMP_DIR}/checksums.txt"

(
  cd "$TMP_DIR"
  sha256sum --check --ignore-missing checksums.txt
)

install -m 0755 "${TMP_DIR}/${SOPS_BIN}" /usr/local/bin/sops

echo "==> Verificando versiones instaladas..."
docker --version
docker compose version
sops --version
echo "==> VM lista. Entornos configurados: ${ENV_LIST[*]}"
echo "    Configura en cada GitHub Environment: VM_HOST, VM_USER (${USER_PREFIX}<env>), VM_SSH_KEY, SOPS_AGE_KEY y la variable APP_PORT."
