FROM docker:27-dind-rootless

ARG SOPS_VERSION=v3.9.4

USER root

# Install matching OpenSSH client and server packages in one transaction.
# Deploy users are created at startup, one per environment listed in LAB_ENVS.
RUN apk add --no-cache --upgrade bash curl jq openssh-client-default openssh-server socat shadow util-linux-misc \
    && chmod u+s /usr/bin/newuidmap /usr/bin/newgidmap \
    && install -d -m 0711 /var/lib/sops-age-cd-demo \
    && install -d -m 0755 /var/run/sshd /run/user \
    && ssh-keygen -A

# Install SOPS binary matching container architecture with SHA-256 verification.
RUN set -euo pipefail; \
    arch="$(uname -m)"; \
    case "$arch" in \
      x86_64) sops_arch="amd64" ;; \
      aarch64|arm64) sops_arch="arm64" ;; \
      *) echo "Unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    bin="sops-${SOPS_VERSION}.linux.${sops_arch}"; \
    base="https://github.com/getsops/sops/releases/download/${SOPS_VERSION}"; \
    curl -fsSL "${base}/${bin}" -o "/tmp/${bin}"; \
    curl -fsSL "${base}/sops-${SOPS_VERSION}.checksums.txt" -o /tmp/checksums.txt; \
    (cd /tmp && sha256sum -c <(grep " ${bin}$" checksums.txt)); \
    install -m 0755 "/tmp/${bin}" /usr/local/bin/sops; \
    rm -f "/tmp/${bin}" /tmp/checksums.txt

RUN printf '%s\n' \
    'PubkeyAuthentication yes' \
    'PasswordAuthentication no' \
    'PermitRootLogin no' \
    'AuthorizedKeysFile .ssh/authorized_keys' \
    >> /etc/ssh/sshd_config

COPY entrypoint.sh /usr/local/bin/lab-entrypoint.sh
RUN chmod +x /usr/local/bin/lab-entrypoint.sh

ENV DOCKER_TLS_CERTDIR=""
EXPOSE 22 18081 18082
ENTRYPOINT ["/usr/local/bin/lab-entrypoint.sh"]
