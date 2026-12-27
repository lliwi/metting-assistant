#!/usr/bin/env bash
# Arranca, para y consulta Metting Agent con Podman (rootless) o Docker Compose.
#
#   ./start.sh                  # arranca (construye las imágenes y espera a que estén sanas)
#   ./start.sh stop             # para y quita los contenedores; los datos (volúmenes) se conservan
#   ./start.sh restart          # para y vuelve a arrancar
#   ./start.sh status           # estado de los servicios
#   ./start.sh logs [servicio]  # últimos logs en directo (p. ej. ./start.sh logs worker-asr)
#
# Opciones (delante o detrás del comando):
#   --dev         desarrollo: añade infra/compose/dev.yaml (puertos locales, Mailpit…)
#   --gpu         añade infra/compose/gpu.yaml (Whisper y pyannote en la GPU)
#   --monitoring  activa Prometheus, Alertmanager y Grafana
#
# Si existe compose.prod.yaml (el servidor de producción) se incluye, salvo con --dev: en
# producción, sin él el despliegue falla; con Podman, compose.prod.podman.yaml si existe. Los
# perfiles de COMPOSE_PROFILES en .env (p. ej. el antivirus) se respetan. El motor lo elige
# scripts/engine.sh: Podman si está instalado; para forzarlo, CONTAINER_ENGINE=docker|podman
# (en el entorno o en .env).
set -euo pipefail
cd "$(dirname "$0")"

command="start"
service=""
dev=false
files=(-f compose.yaml)
profiles=()

for arg in "$@"; do
  case "$arg" in
    start | stop | restart | status | logs) command="$arg" ;;
    --dev)
      dev=true
      files+=(-f infra/compose/dev.yaml)
      ;;
    --gpu) files+=(-f infra/compose/gpu.yaml) ;;
    --monitoring) profiles+=(--profile monitoring) ;;
    -h | --help)
      sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*)
      echo "Opción desconocida: $arg (usa --help)" >&2
      exit 2
      ;;
    *)
      if [ "$command" = "logs" ] && [ -z "$service" ]; then
        service="$arg"
      else
        echo "Argumento desconocido: $arg (usa --help)" >&2
        exit 2
      fi
      ;;
  esac
done

dev_flag=""
if [ "$dev" = true ]; then dev_flag=" --dev"; fi
if [ ! -f .env ]; then
  echo "Falta .env: cópialo de .env.example (o usa scripts/generate-env.sh) y revísalo." >&2
  exit 1
fi
. scripts/engine.sh
if [ "$dev" = false ]; then
  prod_file="$(prod_compose_file)"
  if [ -n "$prod_file" ]; then files+=(-f "$prod_file"); fi
fi

compose() {
  "$CONTAINER_ENGINE" compose "${files[@]}" "${profiles[@]}" "$@"
}

# Datos de PostgreSQL 16 sin pasar a la 18: arrancar dejaría la aplicación con una base de datos
# vacía (los datos no se pierden, pero no se verían). Hay que migrar antes.
check_postgres() {
  local project
  project="$(compose_project)"
  if "$CONTAINER_ENGINE" volume inspect "${project}_postgres_data" >/dev/null 2>&1 \
    && ! "$CONTAINER_ENGINE" volume inspect "${project}_postgres18_data" >/dev/null 2>&1; then
    echo "Hay datos de PostgreSQL 16 sin migrar a la 18 (${project}_postgres_data)." >&2
    echo "Migra primero: scripts/backup.sh && scripts/upgrade-postgres.sh${dev_flag}" >&2
    exit 1
  fi
}

start() {
  check_postgres
  echo "Arrancando Metting Agent con $CONTAINER_ENGINE (${files[*]//-f /})…"
  if [ "$CONTAINER_ENGINE" = podman ]; then
    # podman-compose --wait espera a que migrate (una tarea que termina) esté "running": no
    # acaba nunca o, con --wait-timeout, da por bueno el arranque sin comprobar nada.
    compose up -d --build
    wait_ready
  else
    compose up -d --build --wait --wait-timeout "${WAIT_TIMEOUT:-600}"
  fi
  # migrate ya terminó bien (si no, se habría parado antes y se conserva para ver sus logs):
  # se quita para que no quede como "Exited". El siguiente arranque lo vuelve a crear.
  # Se usa el motor con las etiquetas de Compose (podman-compose no tiene "rm"). Con
  # podman-compose no se puede: crea los contenedores con dependencias de Podman (--requires) y
  # migrate queda hasta el siguiente "stop"; no es un error.
  "$CONTAINER_ENGINE" ps -aq --filter "label=com.docker.compose.project=$(compose_project)" \
    --filter label=com.docker.compose.service=migrate --filter status=exited \
    | xargs -r "$CONTAINER_ENGINE" rm >/dev/null 2>&1 || true
  compose ps
}

# Espera a que los contenedores del proyecto estén sanos (o en marcha, si no tienen
# healthcheck) y las tareas como migrate hayan terminado bien. Falla si algo termina con error
# o si no lo consigue en WAIT_TIMEOUT segundos.
wait_ready() {
  local project deadline states failed pending
  project="$(compose_project)"
  deadline=$((SECONDS + ${WAIT_TIMEOUT:-600}))
  echo "Esperando a que los servicios estén sanos…"
  while :; do
    states="$("$CONTAINER_ENGINE" ps -a --filter "label=com.docker.compose.project=$project" \
      --format '{{.Names}}|{{.Status}}')"
    failed="$(echo "$states" | grep -E '\|Exited \([1-9][0-9]*\)' || true)"
    if [ -n "$failed" ]; then
      echo "Han terminado con error:" >&2
      echo "$failed" | sed 's/^/  /' >&2
      return 1
    fi
    pending="$(echo "$states" | grep -E 'starting|unhealthy|Created|Initialized|Stopping' || true)"
    if [ -n "$states" ] && [ -z "$pending" ]; then
      return 0
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "Tras ${WAIT_TIMEOUT:-600} s siguen sin estar listos:" >&2
      echo "$pending" | sed 's/^/  /' >&2
      return 1
    fi
    sleep 3
  done
}

stop() {
  echo "Parando Metting Agent (los datos se conservan)…"
  # Con todos los perfiles: así también se paran los servicios opcionales que estén en marcha.
  "$CONTAINER_ENGINE" compose "${files[@]}" --profile "*" down --remove-orphans
}

case "$command" in
  start) start ;;
  stop) stop ;;
  restart)
    stop
    start
    ;;
  status) compose ps ;;
  logs)
    if [ -n "$service" ]; then
      compose logs -f --tail 100 "$service"
    else
      compose logs -f --tail 100
    fi
    ;;
esac
