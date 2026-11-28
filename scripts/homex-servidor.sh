#!/usr/bin/env bash
set -euo pipefail

DEPLOY_DIR="${HOMEX_DEPLOY_DIR:-/home/gabriel/HOMEX/homex-deploy-release}"
PROD_ENV="${HOMEX_PROD_ENV:-$DEPLOY_DIR/.env.production}"
DEMO_ENV="${HOMEX_DEMO_ENV:-$DEPLOY_DIR/.env.manual-demo}"
PROD_PROJECT="homex-prod"
DEMO_PROJECT="homex-manual-demo"
CA_CERT="/etc/homex/tls/homex-root-ca.crt"
PROD_URL="https://homex.internal"
DEMO_URL="http://127.0.0.1:18080"
BACKUP_LOCK="/srv/homex/backups/.backup.lock"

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
    return 0
  fi
  if [ "${HOMEX_NONINTERACTIVE:-0}" != "1" ] && [ -t 0 ]; then
    echo "Se requiere sudo interactivo para: systemctl $action $unit"
    sudo systemctl "$action" "$unit"
    return $?
  fi
  echo "AVISO: sudo interactivo requerido. Ejecute manualmente:" >&2
  echo "  sudo systemctl $action $unit" >&2
  return 1
}

wait_healthy() {
  local container="$1"
  local max_tries="${2:-45}"
  local st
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

cmd_iniciar() {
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

  echo "=== Ejecutando smoke tests ==="
  HOMEX_CA_CERT_HOST_PATH="$CA_CERT" HOMEX_SMOKE_BASE_URL="$PROD_URL" \
    sh scripts/smoke.sh

  echo "=== Iniciando Cloudflare Tunnel (homex-cloudflared.service) ==="
  if [ "$(systemctl is-active homex-cloudflared.service 2>/dev/null || true)" = "active" ]; then
    echo "  [OK] homex-cloudflared.service ya estaba activo"
  else
    run_sudo_systemctl start homex-cloudflared.service || true
  fi

  echo "=== PRODUCCIÓN OPERATIVA ==="
  echo "URL privada: $PROD_URL"
  echo "Cloudflare Tunnel: $(systemctl is-active homex-cloudflared.service 2>/dev/null || echo desconocido)"
}

cmd_detener() {
  require_docker
  cd "$DEPLOY_DIR"
  if [ -e "$BACKUP_LOCK" ]; then
    echo "ERROR: Existe un respaldo en curso ($BACKUP_LOCK). Abortando detención." >&2
    exit 1
  fi

  if [ "$(docker inspect -f '{{.State.Running}}' "${PROD_PROJECT}-redis-1" 2>/dev/null || echo false)" = "true" ]; then
    local qlen
    qlen=$(docker exec "${PROD_PROJECT}-redis-1" redis-cli LLEN celery 2>/dev/null || echo 0)
    if [ "$qlen" -gt 0 ]; then
      echo "Esperando drenaje de $qlen tarea(s) en cola Celery..."
      for _ in $(seq 1 15); do
        qlen=$(docker exec "${PROD_PROJECT}-redis-1" redis-cli LLEN celery 2>/dev/null || echo 0)
        [ "$qlen" -eq 0 ] && break
        sleep 2
      done
      if [ "$qlen" -gt 0 ]; then
        echo "ERROR: Aún hay $qlen tarea(s) pendientes en Celery. Reintente luego." >&2
        exit 1
      fi
    fi
  fi

  echo "=== Deteniendo Cloudflare Tunnel (bloqueando tráfico externo) ==="
  if [ "$(systemctl is-active homex-cloudflared.service 2>/dev/null || true)" = "active" ]; then
    run_sudo_systemctl stop homex-cloudflared.service || true
  else
    echo "  [OK] homex-cloudflared.service ya estaba detenido"
  fi

  echo "=== Deteniendo servicios Docker de producción (conservando contenedores y volúmenes) ==="
  prod_compose stop frontend-proxy api beat worker monitor redis postgres
  echo "PRODUCCIÓN DETENIDA (contenedores y volúmenes preservados)"
}

cmd_reiniciar() {
  cmd_detener
  cmd_iniciar
}

cmd_demo_iniciar() {
  require_docker
  cd "$DEPLOY_DIR"
  echo "=== Iniciando demostración ($DEMO_PROJECT) ==="
  demo_compose up -d --no-build postgres redis api worker beat frontend-proxy
  for s in api worker frontend-proxy; do
    wait_healthy "${DEMO_PROJECT}-${s}-1"
  done
  curl -fsS "${DEMO_URL}/api/v1/health/" >/dev/null
  echo "DEMO OPERATIVA: $DEMO_URL"
}

cmd_demo_detener() {
  require_docker
  cd "$DEPLOY_DIR"
  echo "=== Deteniendo demostración ($DEMO_PROJECT) ==="
  demo_compose stop frontend-proxy api beat worker redis postgres
  echo "DEMO DETENIDA (contenedores y volúmenes preservados)"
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
    HOMEX_CA_CERT_HOST_PATH="$CA_CERT" HOMEX_SMOKE_BASE_URL="$PROD_URL" sh scripts/smoke.sh
  else
    echo "AVISO: $PROD_PROJECT está detenido; verificación en vivo omitida."
  fi
}

cmd_respaldar() {
  require_docker
  cd "$DEPLOY_DIR"
  local offsite=0
  if [ "${1:-}" = "--offsite" ]; then
    offsite=1
  fi
  local pg_was_running="false"
  pg_was_running=$(docker inspect -f '{{.State.Running}}' "${PROD_PROJECT}-postgres-1" 2>/dev/null || echo false)
  if [ "$pg_was_running" != "true" ]; then
    echo "Producción detenida: iniciando únicamente postgres para el respaldo..."
    prod_compose up -d --no-deps postgres
    for _ in $(seq 1 30); do
      if prod_compose exec -T postgres sh -eu -c 'psql --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" -c "SELECT 1"' >/dev/null 2>&1; then
        break
      fi
      sleep 1
    done
  fi

  local rc=0
  if [ "$offsite" -eq 1 ]; then
    HOMEX_MEDIA_HOST_PATH=/srv/homex/media HOMEX_BACKUP_ROOT=/srv/homex/backups \
      sh scripts/backup_and_offsite.sh || rc=$?
  else
    HOMEX_MEDIA_HOST_PATH=/srv/homex/media HOMEX_BACKUP_ROOT=/srv/homex/backups \
      sh scripts/backup.sh || rc=$?
  fi

  if [ "$pg_was_running" != "true" ]; then
    echo "Deteniendo postgres temporal (producción permanece detenida)..."
    prod_compose stop postgres
  fi
  return "$rc"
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
  iniciar       Verifica release 0.8.0, inicia homex-prod y activa Cloudflare Tunnel
  detener       Bloquea tráfico (Cloudflare) y detiene homex-prod conservando datos
  reiniciar     Ejecuta detener y luego iniciar
  demo-iniciar  Inicia el ambiente homex-manual-demo (http://127.0.0.1:18080)
  demo-detener  Detiene homex-manual-demo conservando datos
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
    read -r opt
    case "$opt" in
      1|iniciar) cmd_iniciar ;;
      2|detener) cmd_detener ;;
      3|reiniciar) cmd_reiniciar ;;
      4|demo-iniciar) cmd_demo_iniciar ;;
      5|demo-detener) cmd_demo_detener ;;
      6|estado) cmd_estado ;;
      7|logs) cmd_logs ;;
      8|verificar) cmd_verificar ;;
      9|respaldar) cmd_respaldar ;;
      10|recursos) cmd_recursos ;;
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
