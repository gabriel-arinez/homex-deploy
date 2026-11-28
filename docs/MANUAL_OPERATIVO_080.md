# HOMEX — Manual Operativo Definitivo (Release 0.8.0)

## 1. Ubicación Permanente de la Release

- **Directorio operativo de producción**: `/home/gabriel/HOMEX/homex-deploy-release` (worktree independiente de `main`, commit `c31b3957b1c236a30d184dd04a5effec03dc505c`).
- **Archivo de entorno**: `/home/gabriel/HOMEX/homex-deploy-release/.env.production` (permisos `0600`, excluido de Git).
- **Manifiesto definitivo**: `/home/gabriel/HOMEX/homex-deploy-release/releases/manifest.yaml` (`0.8.0`, `status: released`).
- **Almacenamiento persistente**:
  - Multimedia: `/srv/homex/media`
  - Modelo ASR (`faster-whisper-small`): `/srv/homex/asr/faster-whisper-small`
  - Respaldos locales: `/srv/homex/backups`
  - Métricas Prometheus: `/srv/homex/metrics/homex.prom`
  - Certificados TLS internos: `/etc/homex/tls/`
- **Ambientes preservados e independientes**:
  - Checkout original: `/home/gabriel/HOMEX/homex-deploy` (rama `codex/galerias-imagenes`, no modificar).
  - Evaluación local: `~/HOMEX/iniciar-evaluacion.sh --beat` (`homex_evaluacion_final`).

## 2. Administración Bajo Demanda (`~/HOMEX/homex-servidor.sh`)

En modo laptop personal, todos los contenedores de `homex-prod` y `homex-manual-demo` usan `restart: "${HOMEX_RESTART_POLICY:-no}"` (no arrancan automáticamente al encender ni al reiniciar Docker) y `homex-cloudflared.service` se opera manualmente.

Script principal (menú interactivo sin argumentos o subcomandos directos):
```sh
~/HOMEX/homex-servidor.sh [iniciar|detener|reiniciar|demo-iniciar|demo-detener|estado|logs|verificar|respaldar|recursos|ayuda]
```

- `iniciar`: valida bloqueo operativo (`flock`), verifica release `0.8.0`, inicia `homex-prod`, ejecuta smoke interno (`HOMEX_SMOKE_HTTP=0`), inicia y verifica `homex-cloudflared.service` (con `sudo` interactivo sin ignorar errores) y valida acceso HTTPS.
- `detener`: adquiere bloqueo operativo, verifica ausencia de `.backup.lock`, detiene `homex-cloudflared.service` (verificando parada efectiva), detiene `frontend-proxy`, `api` y `beat`, verifica cola Redis y tareas Celery (`active`, `reserved`, `scheduled`) sin ocultar errores de Redis, y detiene `worker`, `monitor`, `redis` y `postgres` conservando contenedores y volúmenes.
- `demo-detener`: detiene `frontend-proxy`, `api` y `beat`, verifica colas Redis y tareas Celery, y detiene `worker`, `redis` y `postgres` conservando datos.
- `respaldar [--offsite]`: ejecuta respaldo local (y Restic R2 con `--offsite`); si producción está detenida, inicia únicamente `postgres` con limpieza automática (`trap`) ante errores o interrupciones, sin reactivar producción.
- Pruebas del administrador: `python3 scripts/test_homex_servidor.py`.

Base Compose manual (`homex-prod`):
```sh
cd /home/gabriel/HOMEX/homex-deploy-release
COMPOSE_CMD="docker compose -f docker-compose.yml -f compose.production.yml --project-name homex-prod --env-file .env.production --profile operations --profile observability"
```

- **Estado de servicios**: `$COMPOSE_CMD ps`
- **Iniciar servicios**: `$COMPOSE_CMD up -d`
- **Detener escritores y proxy ordenadamente**: `$COMPOSE_CMD stop api worker beat frontend-proxy monitor`
- **Detener todo el stack (sin borrar volúmenes)**: `$COMPOSE_CMD stop`
- **Reinicio controlado**: `$COMPOSE_CMD restart api worker frontend-proxy monitor`
- **Verificación Smoke (Django, DB, API, media, HTTPS)**:
  ```sh
  HOMEX_CA_CERT_HOST_PATH=/etc/homex/tls/homex-root-ca.crt \
  HOMEX_SMOKE_BASE_URL=https://homex.internal \
  sh scripts/smoke.sh
  ```
- **Verificar migraciones esperadas**:
  ```sh
  $COMPOSE_CMD exec -T api python /opt/homex-deploy/verify_expected_migrations.py
  ```

## 3. Respaldo y Recuperación

- **Respaldo manual directo**:
  ```sh
  cd /home/gabriel/HOMEX/homex-deploy-release
  HOMEX_MEDIA_HOST_PATH=/srv/homex/media \
  HOMEX_BACKUP_ROOT=/srv/homex/backups \
  sh scripts/backup.sh
  ```
- **Respaldo manual vía systemd (incluye copia cifrada offsite Restic R2)**:
  ```sh
  sudo systemctl start homex-backup.service
  journalctl -u homex-backup.service -n 50 --no-pager
  ```
- **Restauración ordinaria (exige coincidencia exacta del manifiesto)**:
  1. Verificar integridad del respaldo:
     ```sh
     (cd /srv/homex/backups/<homex-YYYYMMDDTHHMMSSZ> && sha256sum -c SHA256SUMS)
     ```
  2. Asegurar que el checkout activo corresponde a la release del respaldo (`releases/manifest.yaml` == `release-manifest.yaml` del respaldo). **No omitir la comprobación de compatibilidad del manifiesto en restauraciones ordinarias.**
  3. Detener escritores y ejecutar restauración:
     ```sh
     cd /home/gabriel/HOMEX/homex-deploy-release
     HOMEX_MEDIA_HOST_PATH=/srv/homex/media \
     sh scripts/restore.sh /srv/homex/backups/<homex-YYYYMMDDTHHMMSSZ> --confirm
     ```
  4. Iniciar servicios y validar con `scripts/smoke.sh`.

## 4. Configuración Efectiva de systemd (`homex-backup`)

- **Temporizador (`homex-backup.timer`)**: diario a las `03:00:00` (`OnCalendar=*-*-* 03:00:00`, `Persistent=false`, `AccuracySec=1min`).
- **Servicio (`homex-backup.service`) con override persistente (`/etc/systemd/system/homex-backup.service.d/override.conf`)**:
  - `WorkingDirectory=/home/gabriel/HOMEX/homex-deploy-release`
  - `ConditionPathExists=/home/gabriel/HOMEX/homex-deploy-release/.env.production`
  - `Environment=HOMEX_BACKUP_SKIP_IF_STOPPED=1` (si producción está detenida, el temporizador omite el respaldo sin reactivarla)
  - `ExecStart=/bin/sh /home/gabriel/HOMEX/homex-deploy-release/scripts/backup_and_offsite.sh`
  - `COMPOSE_PROJECT_NAME=homex-prod`, `HOMEX_ENV_FILE=.env.production`, `HOMEX_MEDIA_HOST_PATH=/srv/homex/media`, `HOMEX_BACKUP_ROOT=/srv/homex/backups`, `HOMEX_BACKUP_RETENTION_DAYS=14`.
