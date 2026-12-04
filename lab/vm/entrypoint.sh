#!/usr/bin/env bash
set -euo pipefail

if [[ -f /run/lab-ssh/authorized_keys ]]; then
  cp /run/lab-ssh/authorized_keys /home/deploy/.ssh/authorized_keys
  chown deploy:deploy /home/deploy/.ssh/authorized_keys
  chmod 0600 /home/deploy/.ssh/authorized_keys
fi

# Forward VM localhost:5000 -> lab-registry:5000 so DinD treats the local registry as HTTP-safe localhost.
socat TCP-LISTEN:5000,bind=127.0.0.1,fork,reuseaddr TCP:lab-registry:5000 &

# Expose the container's 127.0.0.1:8080 service on 0.0.0.0:18080 for host verification curls.
socat TCP-LISTEN:18080,bind=0.0.0.0,fork,reuseaddr TCP:127.0.0.1:8080 &

/usr/sbin/sshd

exec dockerd-entrypoint.sh
