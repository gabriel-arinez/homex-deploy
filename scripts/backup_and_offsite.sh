#!/bin/sh
set -eu

OPS_LOCK=${HOMEX_OPS_LOCK:-/srv/homex/backups/.homex-ops.lock}
if [ "${HOMEX_OPS_LOCK_HELD:-0}" != "1" ]; then
  mkdir -p "$(dirname "$OPS_LOCK")"
  exec 9>"$OPS_LOCK"
  if ! flock -n 9; then
    echo "ERROR: Existe otra operación administrativa HOMEX en curso ($OPS_LOCK)." >&2
    exit 1
  fi
  export HOMEX_OPS_LOCK_HELD=1
fi

if [ "${HOMEX_BACKUP_SKIP_IF_STOPPED:-0}" = "1" ]; then
  compose=${COMPOSE_BIN:-docker compose}
  compose_files=${HOMEX_COMPOSE_FILES:--f docker-compose.yml -f compose.production.yml}
  env_file=${HOMEX_ENV_FILE:-.env.production}
  project=${COMPOSE_PROJECT_NAME:-homex-prod}
  docker info >/dev/null
  # shellcheck disable=SC2086
  $compose $compose_files --project-name "$project" --env-file "$env_file" config --quiet
  # shellcheck disable=SC2086
  running=$($compose $compose_files --project-name "$project" --env-file "$env_file" ps --status running --services)
  if ! printf '%s\n' "$running" | grep -qx "postgres"; then
    echo "homex-backup-skipped-prod-stopped"
    exit 0
  fi
fi

if [ -z "${RESTIC_REPOSITORY:-}" ]; then
  config=${HOMEX_RESTIC_CONFIG:-"${HOME:?}/.config/homex/restic-r2.env"}
  [ -r "$config" ] || { echo "Configuración privada Restic inaccesible" >&2; exit 1; }
  . "$config"
fi
export RESTIC_PASSWORD_FILE=${RESTIC_PASSWORD_FILE:-"${HOME:?}/.config/homex/restic-password"}
: "${RESTIC_REPOSITORY:?RESTIC_REPOSITORY obligatorio}"

# Preflight remoto antes de interrumpir escritores para backup D05.
restic snapshots --json >/dev/null
output=$(sh scripts/backup.sh)
printf '%s\n' "$output"
backup_dir=$(printf '%s\n' "$output" | grep -E '^/[^[:space:]]*/homex-[0-9]{8}T[0-9]{6}Z$' | tail -n 1)
[ -d "$backup_dir" ] || { echo "backup.sh no devolvió una unidad válida" >&2; exit 1; }
sh scripts/backup_restic.sh "$backup_dir"
echo homex-backup-and-offsite-ok
