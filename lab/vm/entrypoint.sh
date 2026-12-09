#!/usr/bin/env bash
set -euo pipefail

# Simulated VM: one Linux user and one rootless Docker daemon per environment in LAB_ENVS,
# mirroring scripts/setup-vm.sh. LAB_ENVS="staging prod" simulates a shared VM.
LAB_ENVS="${LAB_ENVS:-staging prod}"
REGISTRY_IP="$(getent hosts lab-registry | awk '{ print $1; exit }')"

declare -A UIDS=([staging]=10101 [prod]=10102)
declare -A SUBIDS=([staging]=231072 [prod]=296608)

start_env() {
  local env_name="$1" user="deploy-$1" uid="${UIDS[$1]}" runtime home
  runtime="/run/user/${uid}"
  home="/home/${user}"

  if ! id "$user" >/dev/null 2>&1; then
    addgroup -g "$uid" "$user"
    adduser -D -u "$uid" -s /bin/bash -G "$user" "$user"
    usermod -p '*' "$user"
  fi
  grep -q "^${user}:" /etc/subuid || echo "${user}:${SUBIDS[$env_name]}:65536" >> /etc/subuid
  grep -q "^${user}:" /etc/subgid || echo "${user}:${SUBIDS[$env_name]}:65536" >> /etc/subgid
  chmod 0700 "$home"
  install -d -m 0700 -o "$user" -g "$user" "$home/.ssh" "$runtime" "/var/lib/sops-age-cd-demo/${env_name}"
  if [[ -f "/run/lab-ssh/${env_name}.pub" ]]; then
    printf 'restrict %s\n' "$(<"/run/lab-ssh/${env_name}.pub")" > "$home/.ssh/authorized_keys"
    chown "$user:$user" "$home/.ssh/authorized_keys"
    chmod 0600 "$home/.ssh/authorized_keys"
  fi

  # Without systemd, start the per-user rootless daemon directly (the official rootless entrypoint).
  su -s /bin/sh "$user" -c "cd && export HOME='$home' XDG_RUNTIME_DIR='$runtime' DOCKER_TLS_CERTDIR= \
      DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS='--state-dir=$runtime/dockerd-rootless' && \
    exec dockerd-entrypoint.sh dockerd >'$home/dockerd.log' 2>&1" &

  # The rootless daemon has its own network namespace, so its localhost is not the VM's.
  # Forward localhost:5000 inside that namespace to the lab registry (HTTP is trusted on localhost).
  local child_pid=""
  for _ in $(seq 1 60); do
    child_pid="$(cat "$runtime/dockerd-rootless/child_pid" 2>/dev/null || true)"
    [[ -n "$child_pid" && -S "$runtime/docker.sock" ]] && break
    sleep 0.5
  done
  if [[ -z "$child_pid" ]]; then
    echo "Rootless dockerd for ${user} did not start:" >&2
    cat "$home/dockerd.log" >&2 || true
    return 1
  fi
  nsenter -t "$child_pid" -n socat TCP-LISTEN:5000,bind=127.0.0.1,fork,reuseaddr "TCP:${REGISTRY_IP}:5000" &
}

for env_name in $LAB_ENVS; do
  start_env "$env_name"
done

# Expose each environment's loopback port for host verification curls:
# 18081 -> staging (127.0.0.1:8081), 18082 -> prod (127.0.0.1:8080).
socat TCP-LISTEN:18081,bind=0.0.0.0,fork,reuseaddr TCP:127.0.0.1:8081 &
socat TCP-LISTEN:18082,bind=0.0.0.0,fork,reuseaddr TCP:127.0.0.1:8080 &

exec /usr/sbin/sshd -D -e
