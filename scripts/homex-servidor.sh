#!/usr/bin/env bash
set -euo pipefail

DEPLOY_DIR="${HOMEX_DEPLOY_DIR:-/home/gabriel/HOMEX/homex-deploy-release}"
PROD_ENV="${HOMEX_PROD_ENV:-$DEPLOY_DIR/.env.production}"
DEMO_ENV="${HOMEX_DEMO_ENV:-$DEPLOY_DIR/.env.manual-demo}"
PROD_PROJECT="homex-prod"
DEMO_PROJECT="homex-manual-demo"
CA_CERT="${HOMEX_CA_CERT_HOST_PATH:-/etc/homex/tls/homex-root-ca.crt}"
PROD_URL="${HOMEX_SMOKE_BASE_URL:-https://homex.internal}"
DEMO_URL="http://127.0.0.1:18080"
BACKUP_LOCK="${HOMEX_BACKUP_LOCK:-/srv/homex/backups/.backup.lock}"
OPS_LOCK="${HOMEX_OPS_LOCK:-/srv/homex/backups/.homex-ops.lock}"
DRAIN_ATTEMPTS="${HOMEX_DRAIN_ATTEMPTS:-15}"
DRAIN_SLEEP="${HOMEX_DRAIN_SLEEP:-2}"

prod_compose() {
  docker compose \
    -f "$DEPLOY_DIR/docker-compose.yml" \
    -f "$DEPLOY_DIR/compose.production.yml" \
    --project-name "$PROD_PROJECT" \
    --env-file "$PROD_ENV" \
    --profile operations \
    --profile observability \
    "$@"
}

demo_compose() {
  docker compose \
    -f "$DEPLOY_DIR/docker-compose.yml" \
    -f "$DEPLOY_DIR/compose.manual-demo.yml" \
    --project-name "$DEMO_PROJECT" \
    --env-file "$DEMO_ENV" \
    --profile operations \
    "$@"
}

acquire_ops_lock() {
  mkdir -p "$(dirname "$OPS_LOCK")"
  exec 8>"$OPS_LOCK"
  if ! flock -n 8; then
    echo "ERROR: Existe otra operación administrativa o de respaldo en curso ($OPS_LOCK)." >&2
    return 1
  fi
  export HOMEX_OPS_LOCK_HELD=1
}

release_ops_lock() {
  unset HOMEX_OPS_LOCK_HELD || true
  flock -u 8 2>/dev/null || true
  exec 8>&- 2>/dev/null || true
}

require_docker() {
  if ! docker info >/dev/null 2>&1; then
    echo "ERROR: Docker Engine no está disponible o no responde." >&2
    exit 1
  fi
}

run_sudo_systemctl() {
  local action="$1"
  local unit="$2"
  if sudo -n true >/dev/null 2>&1; then
    sudo systemctl "$action" "$unit"
    return $?
  fi
  if [ "${HOMEX_NONINTERACTIVE:-0}" != "1" ] && [ -t 0 ]; then
    echo "Se requiere sudo interactivo para: systemctl $action $unit"
    sudo systemctl "$action" "$unit"
    return $?
  fi
  echo "ERROR: sudo interactivo requerido para: sudo systemctl $action $unit" >&2
  return 1
}

ensure_cloudflared_active() {
  local state
  state=$(systemctl is-active homex-cloudflared.service 2>/dev/null || true)
  if [ "$state" != "active" ]; then
    run_sudo_systemctl start homex-cloudflared.service
    state=$(systemctl is-active homex-cloudflared.service 2>/dev/null || true)
    if [ "$state" != "active" ]; then
      echo "ERROR: homex-cloudflared.service no quedó activo (estado: $state)." >&2
      return 1
    fi
  fi
  echo "  [OK] homex-cloudflared.service activo"
}

ensure_cloudflared_stopped() {
  local state
  state=$(systemctl is-active homex-cloudflared.service 2>/dev/null || true)
  if [ "$state" = "active" ] || [ "$state" = "activating" ] || [ "$state" = "reloading" ]; then
    run_sudo_systemctl stop homex-cloudflared.service
    state=$(systemctl is-active homex-cloudflared.service 2>/dev/null || true)
    if [ "$state" = "active" ] || [ "$state" = "activating" ] || [ "$state" = "reloading" ]; then
      echo "ERROR: homex-cloudflared.service no se detuvo correctamente (estado: $state)." >&2
      return 1
    fi
  fi
  echo "  [OK] homex-cloudflared.service detenido ($state)"
}

wait_healthy() {
  local container="$1"
  local max_tries="${2:-45}"
  local st="missing"
  for _ in $(seq 1 "$max_tries"); do
    st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$container" 2>/dev/null || echo "missing")
    if [ "$st" = "healthy" ]; then
      echo "  [OK] $container healthy"
      return 0
    fi
    sleep 2
  done
  echo "  [ERROR] $container no alcanzó estado healthy (actual: $st)" >&2
  return 1
}

check_celery_drained() {
  local project="$1"
  local redis_c="${project}-redis-1"
  local worker_c="${project}-worker-1"
  local attempt=0

  while true; do
    local qlen=0
    if [ "$(docker inspect -f '{{.State.Running}}' "$redis_c" 2>/dev/null || echo false)" = "true" ]; then
      qlen=$(docker exec "$redis_c" redis-cli LLEN celery)
      case "$qlen" in
        ''|*[!0-9]*)
          echo "ERROR: Respuesta inválida de Redis al consultar cola celery: '$qlen'" >&2
          return 1
          ;;
      esac
    fi

    local pending_worker=0
    if [ "$(docker inspect -f '{{.State.Running}}' "$worker_c" 2>/dev/null || echo false)" = "true" ]; then
      local kind inspect_json count
      for kind in active reserved scheduled; do
        inspect_json=$(docker exec "$worker_c" celery -A config inspect --json "$kind")
        count=$(python3 -c '
import json, sys
data = json.loads(sys.argv[1])
if not isinstance(data, dict) or not data:
    raise SystemExit("Sin respuesta válida de Celery inspect")
total = 0
for worker_name, tasks in data.items():
    if not isinstance(tasks, list):
        raise SystemExit(f"Formato inválido de Celery inspect para {worker_name}")
    total += len(tasks)
print(total)
' "$inspect_json")
        pending_worker=$((pending_worker + count))
      done
    fi

    if [ "$qlen" -eq 0 ] && [ "$pending_worker" -eq 0 ]; then
      echo "  [OK] Cola Redis y tareas Celery (active/reserved/scheduled) vacías en $project"
      return 0
    fi

    attempt=$((attempt + 1))
    if [ "$attempt" -ge "$DRAIN_ATTEMPTS" ]; then
      echo "ERROR: Persisten tareas pendientes en $project (redis_llen=$qlen, celery_tasks=$pending_worker). Parada cancelada de forma segura." >&2
      return 1
    fi
    echo "  Esperando drenaje en $project (redis_llen=$qlen, celery_tasks=$pending_worker)..."
    sleep "$DRAIN_SLEEP"
  done
}

cmd_iniciar() {
  (
    acquire_ops_lock
    trap release_ops_lock EXIT INT TERM
    require_docker
    cd "$DEPLOY_DIR"
    echo "=== Verificando release 0.8.0 ==="
    HOMEX_REQUIRE_COMPOSE_MATCH=1 HOMEX_ENV_FILE="$PROD_ENV" HOMEX_RELEASE_IMAGE_PRECHECK=1 \
      python3 scripts/verify_release_images.py
    HOMEX_REQUIRE_COMPOSE_MATCH=1 HOMEX_ENV_FILE="$PROD_ENV" \
      python3 scripts/verify_release_images.py

    echo "=== Iniciando servicios Docker de producción ($PROD_PROJECT) ==="
    prod_compose up -d --no-build postgres redis api worker beat frontend-proxy monitor

    for s in api worker frontend-proxy monitor; do
      wait_healthy "${PROD_PROJECT}-${s}-1"
    done

    echo "=== Verificando disponibilidad interna (sin túnel) ==="
    HOMEX_SMOKE_HTTP=0 sh scripts/smoke.sh

    echo "=== Iniciando Cloudflare Tunnel (homex-cloudflared.service) ==="
    ensure_cloudflared_active

    echo "=== Verificando acceso HTTPS a través de Cloudflare/Nginx ==="
    curl --fail --silent --show-error --cacert "$CA_CERT" "$PROD_URL/api/v1/health/" >/dev/null
    echo "  [OK] HTTPS verificado: $PROD_URL/api/v1/health/"

    echo "=== PRODUCCIÓN OPERATIVA ==="
    echo "URL privada: $PROD_URL"
  )
}

cmd_detener() {
  (
    acquire_ops_lock
    trap release_ops_lock EXIT INT TERM
    require_docker
    cd "$DEPLOY_DIR"
    if [ -e "$BACKUP_LOCK" ]; then
      echo "ERROR: Existe un respaldo en curso ($BACKUP_LOCK). Abortando detención." >&2
      exit 1
    fi

    echo "=== Bloqueando nuevas solicitudes y deteniendo Beat ==="
    ensure_cloudflared_stopped
    prod_compose stop frontend-proxy api beat

    echo "=== Verificando colas Redis y tareas Celery (active/reserved/scheduled) ==="
    check_celery_drained "$PROD_PROJECT"

    echo "=== Deteniendo worker, monitor, redis y postgres (conservando contenedores y volúmenes) ==="
    prod_compose stop worker monitor redis postgres
    echo "PRODUCCIÓN DETENIDA (contenedores y volúmenes preservados)"
  )
}

cmd_reiniciar() {
  cmd_detener
  cmd_iniciar
}

cmd_demo_iniciar() {
  (
    acquire_ops_lock
    trap release_ops_lock EXIT INT TERM
    require_docker
    cd "$DEPLOY_DIR"
    echo "=== Iniciando demostración ($DEMO_PROJECT) ==="
    demo_compose up -d --no-build postgres redis api worker beat frontend-proxy
    for s in api worker frontend-proxy; do
      wait_healthy "${DEMO_PROJECT}-${s}-1"
    done
    curl --fail --silent --show-error "${DEMO_URL}/api/v1/health/" >/dev/null
    echo "DEMO OPERATIVA: $DEMO_URL"
  )
}

cmd_demo_detener() {
  (
    acquire_ops_lock
    trap release_ops_lock EXIT INT TERM
    require_docker
    cd "$DEPLOY_DIR"
    echo "=== Bloqueando nuevas solicitudes y deteniendo Beat en demostración ==="
    demo_compose stop frontend-proxy api beat
    echo "=== Verificando colas Redis y tareas Celery en demostración ==="
    check_celery_drained "$DEMO_PROJECT"
    echo "=== Deteniendo worker, redis y postgres en demostración ==="
    demo_compose stop worker redis postgres
    echo "DEMO DETENIDA (contenedores y volúmenes preservados)"
  )
}

cmd_estado() {
  echo "=== Producción ($PROD_PROJECT) ==="
  docker ps -a --filter "label=com.docker.compose.project=$PROD_PROJECT" \
    --format "table {{.Names}}\t{{.Status}}\t{{.Image}}"
  echo "=== Demostración ($DEMO_PROJECT) ==="
  docker ps -a --filter "label=com.docker.compose.project=$DEMO_PROJECT" \
    --format "table {{.Names}}\t{{.Status}}\t{{.Image}}"
  echo "=== Systemd HOMEX ==="
  for u in homex-cloudflared.service homex-backup.timer homex-backup.service; do
    printf "  %-28s enabled=%-8s active=%s\n" "$u" \
      "$(systemctl is-enabled "$u" 2>/dev/null || echo n/a)" \
      "$(systemctl is-active "$u" 2>/dev/null || echo n/a)"
  done
  echo "=== Evaluación local (independiente) ==="
  docker ps --filter "name=evaluacion" --format "table {{.Names}}\t{{.Status}}" || true
}

cmd_logs() {
  require_docker
  cd "$DEPLOY_DIR"
  prod_compose logs --tail=80 "$@"
}

cmd_verificar() {
  require_docker
  cd "$DEPLOY_DIR"
  HOMEX_REQUIRE_COMPOSE_MATCH=1 HOMEX_ENV_FILE="$PROD_ENV" HOMEX_RELEASE_IMAGE_PRECHECK=1 \
    python3 scripts/verify_release_images.py
  HOMEX_REQUIRE_COMPOSE_MATCH=1 HOMEX_ENV_FILE="$PROD_ENV" \
    python3 scripts/verify_release_images.py
  if [ "$(docker inspect -f '{{.State.Running}}' "${PROD_PROJECT}-api-1" 2>/dev/null || echo false)" = "true" ]; then
    prod_compose exec -T api python /opt/homex-deploy/verify_expected_migrations.py
    HOMEX_SMOKE_HTTP=0 sh scripts/smoke.sh
    if [ "$(systemctl is-active homex-cloudflared.service 2>/dev/null || true)" = "active" ]; then
      curl --fail --silent --show-error --cacert "$CA_CERT" "$PROD_URL/api/v1/health/" >/dev/null
      echo "  [OK] HTTPS externo/túnel verificado"
    else
      echo "AVISO: homex-cloudflared.service está detenido; smoke HTTPS externo omitido."
    fi
  else
    echo "AVISO: $PROD_PROJECT está detenido; verificación en vivo omitida."
  fi
}

cmd_respaldar() {
  (
    acquire_ops_lock
    require_docker
    cd "$DEPLOY_DIR"
    local offsite=0
    if [ "${1:-}" = "--offsite" ]; then
      offsite=1
    fi

    local pg_was_running="false"
    STARTED_TEMP_PG=0
    pg_was_running=$(docker inspect -f '{{.State.Running}}' "${PROD_PROJECT}-postgres-1" 2>/dev/null || echo false)

    cleanup_respaldo() {
      local rc=$?
      trap - EXIT INT TERM
      if [ "${STARTED_TEMP_PG:-0}" -eq 1 ]; then
        echo "Limpieza: deteniendo postgres temporal (producción permanece detenida)..."
        prod_compose stop postgres >/dev/null 2>&1 || true
        STARTED_TEMP_PG=0
      fi
      release_ops_lock
      exit "$rc"
    }
    trap cleanup_respaldo EXIT INT TERM

    if [ "$pg_was_running" != "true" ]; then
      echo "Producción detenida: iniciando únicamente postgres para el respaldo..."
      STARTED_TEMP_PG=1
      prod_compose up -d --no-deps postgres
      local pg_ready=0
      for _ in $(seq 1 30); do
        if prod_compose exec -T postgres sh -eu -c 'psql --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" -c "SELECT 1"' >/dev/null 2>&1; then
          pg_ready=1
          break
        fi
        sleep 1
      done
      [ "$pg_ready" -eq 1 ] || { echo "ERROR: postgres temporal no quedó disponible." >&2; exit 1; }
    fi

    if [ "$offsite" -eq 1 ]; then
      HOMEX_MEDIA_HOST_PATH=/srv/homex/media HOMEX_BACKUP_ROOT=/srv/homex/backups \
        sh scripts/backup_and_offsite.sh
    else
      HOMEX_MEDIA_HOST_PATH=/srv/homex/media HOMEX_BACKUP_ROOT=/srv/homex/backups \
        sh scripts/backup.sh
    fi
  )
}

cmd_recursos() {
  echo "=== Memoria y Disco ==="
  free -h
  df -h / /home /srv/homex
  echo "=== Docker System DF ==="
  docker system df
  if [ -n "$(docker ps -q --filter 'name=homex-')" ]; then
    echo "=== Consumo contenedores HOMEX activos ==="
    docker stats --no-stream --format "table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}" $(docker ps -q --filter 'name=homex-')
  fi
}

cmd_ayuda() {
  cat <<EOF
Uso: $(basename "$0") [comando]

Comandos disponibles:
  iniciar       Verifica release 0.8.0, inicia homex-prod, valida interno, activa Cloudflare y valida HTTPS
  detener       Detiene Cloudflare, frontend, api, beat; drena Celery/Redis y detiene worker, monitor, redis, postgres
  reiniciar     Ejecuta detener y luego iniciar
  demo-iniciar  Inicia el ambiente homex-manual-demo (http://127.0.0.1:18080)
  demo-detener  Detiene demostración drenando colas Celery/Redis sin borrar datos
  estado        Muestra estado de producción, demo, systemd y evaluación local
  logs [svc]    Muestra logs recientes de homex-prod (opcional: servicio)
  verificar     Verifica imágenes, manifiesto, migraciones y smoke tests
  respaldar     Ejecuta respaldo local (agregar --offsite para Restic R2)
  recursos      Muestra uso de RAM, disco y Docker sin eliminar datos
  ayuda         Muestra esta ayuda

Sin argumentos abre el menú interactivo.
EOF
}

menu_interactivo() {
  while true; do
    echo ""
    echo "====== HOMEX — Administración del Servidor (Release 0.8.0) ======"
    echo " 1) iniciar       (Producción + Cloudflare)"
    echo " 2) detener       (Cloudflare + Producción)"
    echo " 3) reiniciar     (Producción)"
    echo " 4) demo-iniciar  (Demostración)"
    echo " 5) demo-detener  (Demostración)"
    echo " 6) estado"
    echo " 7) logs"
    echo " 8) verificar"
    echo " 9) respaldar     (Local)"
    echo "10) recursos"
    echo "11) ayuda"
    echo " 0) salir"
    printf "Seleccione una opción: "
    read -r opt || exit 0
    case "$opt" in
      1|iniciar) cmd_iniciar </dev/null || echo "AVISO: iniciar finalizó con error." ;;
      2|detener) cmd_detener </dev/null || echo "AVISO: detener finalizó con error." ;;
      3|reiniciar) cmd_reiniciar </dev/null || echo "AVISO: reiniciar finalizó con error." ;;
      4|demo-iniciar) cmd_demo_iniciar </dev/null || echo "AVISO: demo-iniciar finalizó con error." ;;
      5|demo-detener) cmd_demo_detener </dev/null || echo "AVISO: demo-detener finalizó con error." ;;
      6|estado) cmd_estado </dev/null || echo "AVISO: estado finalizó con error." ;;
      7|logs) cmd_logs </dev/null || echo "AVISO: logs finalizó con error." ;;
      8|verificar) cmd_verificar </dev/null || echo "AVISO: verificar finalizó con error." ;;
      9|respaldar) cmd_respaldar </dev/null || echo "AVISO: respaldar finalizó con error." ;;
      10|recursos) cmd_recursos </dev/null || echo "AVISO: recursos finalizó con error." ;;
      11|ayuda) cmd_ayuda ;;
      0|salir|q) exit 0 ;;
      *) echo "Opción no válida: $opt" ;;
    esac
  done
}

if [ "$#" -eq 0 ]; then
  menu_interactivo
fi

cmd="$1"
shift
case "$cmd" in
  iniciar) cmd_iniciar "$@" ;;
  detener) cmd_detener "$@" ;;
  reiniciar) cmd_reiniciar "$@" ;;
  demo-iniciar) cmd_demo_iniciar "$@" ;;
  demo-detener) cmd_demo_detener "$@" ;;
  estado) cmd_estado "$@" ;;
  logs) cmd_logs "$@" ;;
  verificar) cmd_verificar "$@" ;;
  respaldar) cmd_respaldar "$@" ;;
  recursos) cmd_recursos "$@" ;;
  ayuda|-h|--help) cmd_ayuda ;;
  *) echo "Comando desconocido: $cmd" >&2; cmd_ayuda; exit 2 ;;
esac
