#!/usr/bin/env bash
# Prueba el arranque real (start.sh --dev) con Podman simulado, sin construir ni arrancar contenedores.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/project/scripts" "$tmp/bin"
cp "$root/start.sh" "$tmp/project/"
cp "$root/scripts/engine.sh" "$tmp/project/scripts/"
touch "$tmp/project/.env"
export PATH="$tmp/bin:$PATH"
export CONTAINER_ENGINE=podman COMPOSE_PROJECT_NAME=metting-test WAIT_TIMEOUT=0
export MOCK_CALLS="$tmp/calls"

cat > "$tmp/bin/podman" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  volume)
    # No hay datos de PostgreSQL 16 pendientes de migrar.
    exit 1
    ;;
  compose)
    printf '%s\n' "$*" >> "$MOCK_CALLS"
    case "$*" in
      *" config --services")
        if [ "${MOCK_CONFIG_ERROR:-0}" = 1 ]; then exit 1; fi
        printf '%s\n' "$MOCK_SERVICES"
        ;;
      *" up -d --build" | *" ps") ;;
      *) exit 99 ;;
    esac
    ;;
  ps)
    if [[ "$*" == *"status=exited"* ]]; then
      printf '%s\n' mock-migrate
    elif [ -n "$MOCK_STATES" ]; then
      # inspect recibe al menos un ID; devuelve los campos de los contenedores simulados.
      printf '%s\n' mock-container
    fi
    ;;
  container)
    [ "$2" = inspect ] && [ "$3" = --format ] || exit 99
    if [ "${MOCK_INSPECT_ERROR:-0}" = 1 ]; then exit 1; fi
    if [ -n "${MOCK_FIRST_STATES:-}" ] && ! grep -qx first-inspect "$MOCK_CALLS"; then
      echo first-inspect >> "$MOCK_CALLS"
      printf '%s\n' "$MOCK_FIRST_STATES"
    else
      printf '%s\n' "$MOCK_STATES"
    fi
    ;;
  rm)
    echo cleanup >> "$MOCK_CALLS"
    ;;
  *) exit 99 ;;
esac
MOCK
chmod +x "$tmp/bin/podman"

normal_services=$'migrate\napi\nworker\nscheduler'
migrate_ok='migrate||migrate-1|exited|0|none'
api_ok='api||api-1|running|0|healthy'
worker_ok='worker||worker-1|running|0|healthy'
scheduler_ok='scheduler||scheduler-1|running|0|none'
normal_states="$migrate_ok"$'\n'"$api_ok"$'\n'"$worker_ok"$'\n'"$scheduler_ok"

run_case() {
  local name="$1" expected="$2" message="$3" actual=0
  export MOCK_SERVICES="$4" MOCK_STATES="$5"
  shift 5
  : > "$MOCK_CALLS"
  (
    cd "$tmp/project"
    bash start.sh --dev "$@"
  ) > "$tmp/output" 2>&1 || actual=$?
  if [ "$actual" != "$expected" ] || ! grep -Fq "$message" "$tmp/output"; then
    echo "FALLO: $name (esperado=$expected, obtenido=$actual)" >&2
    cat "$tmp/output" >&2
    exit 1
  fi
  # Sólo se limpia migrate después de confirmar el arranque.
  if [ "$expected" = 0 ]; then
    grep -qx cleanup "$MOCK_CALLS"
  elif grep -qx cleanup "$MOCK_CALLS"; then
    echo "FALLO: $name eliminó migrate antes de confirmar el arranque." >&2
    exit 1
  fi
  echo "OK: $name"
}

run_case normal 0 "Esperando" "$normal_services" "$normal_states"
run_case worker_exit_0 1 "código 0" "$normal_services" \
  "${normal_states/"$worker_ok"/'worker||worker-1|exited|0|none'}"
run_case worker_exit_2 1 "código 2" "$normal_services" \
  "${normal_states/"$worker_ok"/'worker||worker-1|exited|2|none'}"
run_case migration_running 1 "debe terminar con código 0" "$normal_services" \
  "${normal_states/"$migrate_ok"/'migrate||migrate-1|running|0|none'}"
run_case migration_failed 1 "código 7" "$normal_services" \
  "${normal_states/"$migrate_ok"/'migrate||migrate-1|exited|7|none'}"
run_case migration_missing 1 "migrate: falta el contenedor" "$normal_services" \
  "$api_ok"$'\n'"$worker_ok"$'\n'"$scheduler_ok"
run_case worker_paused 1 "paused" "$normal_services" \
  "${normal_states/"$worker_ok"/'worker||worker-1|paused|0|healthy'}"
run_case worker_missing 1 "worker: falta el contenedor" "$normal_services" \
  "$migrate_ok"$'\n'"$api_ok"$'\n'"$scheduler_ok"
run_case worker_starting 1 "healthcheck starting" "$normal_services" \
  "${normal_states/"$worker_ok"/'worker||worker-1|running|0|starting'}"
run_case worker_unhealthy 1 "healthcheck unhealthy" "$normal_services" \
  "${normal_states/"$worker_ok"/'worker||worker-1|running|0|unhealthy'}"
run_case unknown_health 1 "healthcheck unknown" "$normal_services" \
  "${normal_states/"$worker_ok"/'worker||worker-1|running|0|unknown'}"
run_case unknown_state 1 "unknown" "$normal_services" \
  "${normal_states/"$worker_ok"/'worker||worker-1|unknown|0|healthy'}"
run_case no_containers 1 "falta el contenedor" "$normal_services" ""
run_case empty_config 1 "ningún servicio esperado" "" "$normal_states"
run_case inactive_profile_and_oneoff 0 "Esperando" "$normal_services" \
  "$normal_states"$'\n''grafana||grafana-1|exited|1|none'$'\n''worker|True|worker-run|exited|1|none'
run_case active_profile_missing 1 "grafana: falta el contenedor" "$normal_services"$'\n'grafana \
  "$normal_states" --monitoring
grep -Fq -- '--profile monitoring config --services' "$MOCK_CALLS"
run_case active_profile_healthy 0 "Esperando" "$normal_services"$'\n'grafana \
  "$normal_states"$'\n''grafana||grafana-1|running|0|healthy' --monitoring
run_case oneoff_does_not_replace_worker 1 "worker: falta el contenedor" "$normal_services" \
  "${normal_states/"$worker_ok"/'worker|true|worker-run|running|0|healthy'}"

export MOCK_CONFIG_ERROR=1
run_case config_failed 1 "No se pudo determinar" "$normal_services" "$normal_states"
unset MOCK_CONFIG_ERROR
export MOCK_INSPECT_ERROR=1
run_case inspect_failed 1 "No se pudo inspeccionar" "$normal_services" "$normal_states"
unset MOCK_INSPECT_ERROR

# También se comprueba que una migración en marcha no impide un arranque válido
# si termina correctamente antes del plazo.
export WAIT_TIMEOUT=10
export MOCK_FIRST_STATES="${normal_states/"$migrate_ok"/'migrate||migrate-1|running|0|none'}"
run_case migration_then_ready 0 "Esperando" "$normal_services" "$normal_states"
unset MOCK_FIRST_STATES
