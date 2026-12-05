#!/usr/bin/env bash
# Arranca, para y consulta Metting Agent con Docker Compose.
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
# producción, sin él el despliegue falla. Los perfiles de COMPOSE_PROFILES en .env (p. ej. el
# antivirus) se respetan.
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
      sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'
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
if [ -f compose.prod.yaml ] && [ "$dev" = false ]; then
  files+=(-f compose.prod.yaml)
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "No se encuentra docker." >&2
  exit 1
fi
if [ ! -f .env ]; then
  echo "Falta .env: cópialo de .env.example (o usa scripts/generate-env.sh) y revísalo." >&2
  exit 1
fi

compose() {
  docker compose "${files[@]}" "${profiles[@]}" "$@"
}

# Datos de PostgreSQL 16 sin pasar a la 18: arrancar dejaría la aplicación con una base de datos
# vacía (los datos no se pierden, pero no se verían). Hay que migrar antes.
check_postgres() {
  local project
  project="$(compose config 2>/dev/null | sed -n 's/^name: //p' | head -1)"
  if docker volume inspect "${project}_postgres_data" >/dev/null 2>&1 \
    && ! docker volume inspect "${project}_postgres18_data" >/dev/null 2>&1; then
    echo "Hay datos de PostgreSQL 16 sin migrar a la 18 (${project}_postgres_data)." >&2
    echo "Migra primero: scripts/backup.sh && scripts/upgrade-postgres.sh${dev_flag}" >&2
    exit 1
  fi
}

start() {
  check_postgres
  echo "Arrancando Metting Agent (${files[*]//-f /})…"
  compose up -d --build --wait
  compose ps
}

stop() {
  echo "Parando Metting Agent (los datos se conservan)…"
  # Con todos los perfiles: así también se paran los servicios opcionales que estén en marcha.
  docker compose "${files[@]}" --profile "*" down --remove-orphans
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
