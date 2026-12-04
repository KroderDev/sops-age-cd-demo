#!/usr/bin/env bash
set -euo pipefail

# Provisiona una VM Ubuntu con Docker Engine, Docker Compose plugin y SOPS.
# Uso: sudo bash scripts/setup-vm.sh

SOPS_VERSION="${SOPS_VERSION:-v3.9.4}"
DEPLOY_USER="${DEPLOY_USER:-${SUDO_USER:-$USER}}"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Este script debe ejecutarse con sudo o como root." >&2
  exit 1
fi

echo "==> Instalando dependencias base..."
apt-get update -y
apt-get install -y ca-certificates curl gnupg

echo "==> Configurando repositorio oficial de Docker..."
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

# shellcheck disable=SC1091
. /etc/os-release
echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
  ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list

echo "==> Instalando Docker Engine y Docker Compose plugin..."
apt-get update -y
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

systemctl enable --now docker

if [[ -n "$DEPLOY_USER" && "$DEPLOY_USER" != "root" ]] && id "$DEPLOY_USER" >/dev/null 2>&1; then
  usermod -aG docker "$DEPLOY_USER"
  echo "==> Usuario '$DEPLOY_USER' agregado al grupo 'docker' (requiere nueva sesión SSH para aplicar)."
fi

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
echo "==> VM lista para despliegues con Docker Compose y SOPS."
