#!/usr/bin/env bash
# Runs scripts/homelab-deploy against real Docker, with a stand-in for the homelab-backup
# container. Needs Linux (flock, GNU base64) and no container named homelab-backup.
set -euo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/scripts/homelab-deploy"
app=homelab-deploy-test
image=busybox:1.37
tmp="$(mktemp -d)"
export HOMELAB_APPS_ROOT="$tmp/apps" HOMELAB_WAIT_TIMEOUT=60

if docker inspect homelab-backup >/dev/null 2>&1; then
  echo "a container named homelab-backup exists; not touching it" >&2
  exit 1
fi

remove_app() { docker ps -aq --filter "label=com.docker.compose.project=$app" | xargs -r docker rm -f >/dev/null; }
cleanup() {
  remove_app
  docker rm -f homelab-backup >/dev/null 2>&1 || true
  docker volume rm "${app}_data" >/dev/null 2>&1 || true
  docker network rm "${app}_default" >/dev/null 2>&1 || true
  rm -rf -- "$tmp"
}
trap cleanup EXIT

backup_service() { # backup_service <exit code>: records its arguments, then exits with the code
  docker rm -f homelab-backup >/dev/null 2>&1 || true
  docker run -d --init --name homelab-backup "$image" sh -c \
    "printf '#!/bin/sh\necho \"\$@\" >>/calls\nexit $1\n' >/bin/homelab-backup
     chmod +x /bin/homelab-backup; touch /calls; sleep 3600" >/dev/null
  until docker exec homelab-backup test -e /calls; do sleep 0.2; done
}
calls() { docker exec homelab-backup cat /calls; }

n=0
deploy() { # deploy <label> [skip]: sets $status, $out and $commit
  n=$((n + 1))
  commit="$(printf '%040d' "$n")"
  local bundle="$tmp/bundle-$n"
  mkdir -p "$bundle/app"
  printf 'docker-compose.yml' >"$bundle/compose-file"
  printf "IMAGE_TAG='%s'\n" "$commit" >"$bundle/app/.env"
  [[ "${2-}" != skip ]] || touch "$bundle/skip-backup"
  cat >"$bundle/app/docker-compose.yml" <<YAML
services:
  web:
    image: $image
    init: true
    command: sleep 3600
    environment: { COMMIT: "\${IMAGE_TAG:?}" }
    labels: { $1: /data }
    volumes: ["data:/data"]
volumes:
  data:
YAML
  status=0
  out="$(bash "$script" "$bundle" "$app" "$commit" 2>&1)" || status=$?
}
running() { docker exec "$app-web-1" printenv COMMIT; }

check() { # check <name> <command...>
  local name="$1"; shift
  if "$@"; then
    echo "ok    $name"
  else
    printf 'FAIL  %s\n%s\n' "$name" "$out"
    exit 1
  fi
}
deployed() { [[ $status -eq 0 && "$(running)" == "$commit" ]]; }
stopped_at() { # stopped_at <commit>: the deploy failed and <commit> still runs
  [[ $status -ne 0 && "$(running)" == "$1" ]] && grep -q "$1" "$HOMELAB_APPS_ROOT/$app/current/.env"
}

deploy other.label
check "no labels: deploys without the backup service" deployed

deploy homelab.backup.paths
check "labels only in the new version: deploys without a backup" deployed

deploy homelab.backup.paths
check "backup service missing: stops" stopped_at "$(printf '%040d' 2)"

backup_service 0
deploy homelab.backup.paths
check "backup works: deploys" deployed
check "  after exactly one backup of the app" test "$(calls)" = "run --pre-deploy $app"
good="$commit"

backup_service 1
deploy homelab.backup.paths
check "backup fails: stops" stopped_at "$good"

deploy homelab.backup.paths skip
check "backup fails, but skipped: deploys" deployed
check "  without asking for a backup" test "$(calls | wc -l)" -eq 1

backup_service 0
remove_app
deploy homelab.backup.paths
check "data without containers: stops" test "$status" -ne 0
check "  and starts nothing" test -z "$(docker ps -aq --filter "label=com.docker.compose.project=$app")"

docker volume rm "${app}_data" >/dev/null
deploy homelab.backup.paths
check "first deploy: goes ahead" deployed
check "  without a backup" test -z "$(calls)"
