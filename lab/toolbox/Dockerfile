FROM alpine:3.21

ARG ACT_VERSION=v0.2.74
ARG SOPS_VERSION=v3.9.4
ARG AGE_VERSION=v1.2.1

RUN apk add --no-cache \
    bash \
    ca-certificates \
    curl \
    docker-cli \
    docker-cli-compose \
    git \
    jq \
    nodejs \
    openssh-client

# Install act, sops, and age matching container architecture.
RUN set -euo pipefail; \
    arch="$(uname -m)"; \
    case "$arch" in \
      x86_64) go_arch="amd64"; act_arch="x86_64" ;; \
      aarch64|arm64) go_arch="arm64"; act_arch="arm64" ;; \
      *) echo "Unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    # sops (verified via release checksums)
    sops_bin="sops-${SOPS_VERSION}.linux.${go_arch}"; \
    sops_base="https://github.com/getsops/sops/releases/download/${SOPS_VERSION}"; \
    curl -fsSL "${sops_base}/${sops_bin}" -o "/tmp/${sops_bin}"; \
    curl -fsSL "${sops_base}/sops-${SOPS_VERSION}.checksums.txt" -o /tmp/sops-checksums.txt; \
    (cd /tmp && sha256sum -c <(grep " ${sops_bin}$" sops-checksums.txt)); \
    install -m 0755 "/tmp/${sops_bin}" /usr/local/bin/sops; \
    # act (verified via release checksums)
    act_tar="act_Linux_${act_arch}.tar.gz"; \
    act_base="https://github.com/nektos/act/releases/download/${ACT_VERSION}"; \
    curl -fsSL "${act_base}/${act_tar}" -o "/tmp/${act_tar}"; \
    curl -fsSL "${act_base}/checksums.txt" -o /tmp/act-checksums.txt; \
    (cd /tmp && sha256sum -c <(grep " ${act_tar}$" act-checksums.txt)); \
    tar -xzf "/tmp/${act_tar}" -C /usr/local/bin act; \
    chmod 0755 /usr/local/bin/act; \
    # age
    age_tar="age-${AGE_VERSION}-linux-${go_arch}.tar.gz"; \
    curl -fsSL "https://github.com/FiloSottile/age/releases/download/${AGE_VERSION}/${age_tar}" -o "/tmp/${age_tar}"; \
    tar -xzf "/tmp/${age_tar}" -C /tmp; \
    install -m 0755 /tmp/age/age /usr/local/bin/age; \
    install -m 0755 /tmp/age/age-keygen /usr/local/bin/age-keygen; \
    rm -rf /tmp/*

# The same image runs the local Actions jobs that build and push the app.
RUN apk add --no-cache docker-cli-buildx

# OpenSSH requires a passwd entry for the numeric UID passed to docker run.
ARG TOOLBOX_UID=1000
ARG TOOLBOX_GID=1000
RUN set -eu; \
    if ! getent passwd "$TOOLBOX_UID" >/dev/null; then \
      group="$(getent group "$TOOLBOX_GID" || true)"; \
      group="${group%%:*}"; \
      if [ -z "$group" ]; then \
        group=toolbox; \
        addgroup -g "$TOOLBOX_GID" "$group"; \
      fi; \
      adduser -D -H -h /tmp/toolbox-home -s /bin/bash -u "$TOOLBOX_UID" -G "$group" toolbox; \
    fi

CMD ["bash"]
