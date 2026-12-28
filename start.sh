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
  local project deadline services ids_text states svc oneoff name state code health format
  local -a ids=() pending=() failed=()
  local -A expected=() seen=()
  project="$(compose_project)"
  # El mismo modelo de Compose que up: incluye los overrides y sólo los perfiles activos.
  if ! services="$(compose config --services)"; then
    echo "No se pudo determinar qué servicios deben arrancar." >&2
    return 1
  fi
  while IFS= read -r svc; do
    if [ -n "$svc" ]; then expected["$svc"]=1; fi
  done <<< "$services"
  if [ "${#expected[@]}" -eq 0 ]; then
    echo "Compose no devolvió ningún servicio esperado." >&2
    return 1
  fi

  # No interpretar el texto de .Status (p. ej. "Up", "Exited (0)").
  # Health puede no existir hasta que el healthcheck se ejecuta por primera vez.
  format='{{index .Config.Labels "com.docker.compose.service"}}|{{index .Config.Labels "com.docker.compose.oneoff"}}|{{.Name}}|{{.State.Status}}|{{.State.ExitCode}}|{{if and .Config.Healthcheck .Config.Healthcheck.Test}}{{if eq (index .Config.Healthcheck.Test 0) "NONE"}}none{{else}}{{with .State.Health}}{{.Status}}{{else}}unknown{{end}}{{end}}{{else}}none{{end}}'
  deadline=$((SECONDS + ${WAIT_TIMEOUT:-600}))
  echo "Esperando a que los servicios estén sanos…"
  while :; do
    pending=()
    failed=()
    seen=()
    if ! ids_text="$("$CONTAINER_ENGINE" ps -aq --filter "label=com.docker.compose.project=$project")"; then
      echo "No se pudo consultar los contenedores del proyecto." >&2
      return 1
    fi
    if [ -n "$ids_text" ]; then
      mapfile -t ids <<< "$ids_text"
      if ! states="$("$CONTAINER_ENGINE" container inspect --format "$format" "${ids[@]}")"; then
        echo "No se pudo inspeccionar los contenedores del proyecto." >&2
        return 1
      fi
      while IFS='|' read -r svc oneoff name state code health; do
        # Ignora ejecuciones puntuales (compose run) y restos de perfiles no habilitados.
        if [ -z "$svc" ] || [ "${oneoff,,}" = true ] || [ -z "${expected[$svc]+x}" ]; then
          continue
        fi
        seen["$svc"]=1
        case "$state" in
          exited | stopped)
            if [ "$svc" = migrate ] && [ "$state" = exited ] && [ "$code" = 0 ]; then
              continue
            fi
            if [ "$code" != 0 ] || [ "$state" = exited ]; then
              failed+=("$name ($svc): $state, código $code")
            else
              pending+=("$name ($svc): $state")
            fi
            ;;
          dead)
            failed+=("$name ($svc): $state")
            ;;
          running)
            if [ "$svc" = migrate ]; then
              pending+=("$name ($svc): debe terminar con código 0")
            elif [ "$health" != none ] && [ "$health" != healthy ]; then
              pending+=("$name ($svc): healthcheck ${health:-unknown}")
            fi
            ;;
          *)
            pending+=("$name ($svc): ${state:-desconocido}")
            ;;
        esac
      done <<< "$states"
    fi
    for svc in "${!expected[@]}"; do
      if [ -z "${seen[$svc]+x}" ]; then
        pending+=("$svc: falta el contenedor")
      fi
    done
    if [ "${#failed[@]}" -gt 0 ]; then
      echo "Han terminado o fallado servicios:" >&2
      printf '  %s\n' "${failed[@]}" >&2
      return 1
    fi
    if [ "${#pending[@]}" -eq 0 ]; then
      return 0
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "Tras ${WAIT_TIMEOUT:-600} s siguen sin estar listos:" >&2
      printf '  %s\n' "${pending[@]}" >&2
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
