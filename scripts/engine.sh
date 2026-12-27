# Motor de contenedores de start.sh y scripts/*.sh: Podman (rootless) o Docker.
# Se incluye con `. scripts/engine.sh` y deja en CONTAINER_ENGINE el comando a usar.
#
#   CONTAINER_ENGINE=docker ./start.sh     # fuerza un motor (también en .env)
#
# Sin indicarlo: Podman si está instalado; si no, Docker. Compose se ejecuta con
# `podman compose` (el proveedor que configure containers.conf) o `docker compose`.
if [ -z "${CONTAINER_ENGINE:-}" ] && [ -f .env ]; then
  CONTAINER_ENGINE="$(sed -n 's/^CONTAINER_ENGINE=//p' .env | tail -1 | tr -d "'\"")"
fi
if [ -z "${CONTAINER_ENGINE:-}" ]; then
  if command -v podman >/dev/null 2>&1; then
    CONTAINER_ENGINE=podman
  elif command -v docker >/dev/null 2>&1; then
    CONTAINER_ENGINE=docker
  fi
fi
case "${CONTAINER_ENGINE:-}" in
  podman | docker) ;;
  "") echo "No se encuentra podman ni docker." >&2; exit 1 ;;
  *) echo "CONTAINER_ENGINE debe ser podman o docker (no '$CONTAINER_ENGINE')." >&2; exit 1 ;;
esac
if ! command -v "$CONTAINER_ENGINE" >/dev/null 2>&1; then
  echo "No se encuentra $CONTAINER_ENGINE." >&2
  exit 1
fi
export CONTAINER_ENGINE

# Nombre del proyecto de Compose (prefijo de contenedores y volúmenes), calculado como lo hace
# Compose: COMPOSE_PROJECT_NAME o el nombre del directorio. `compose config` no sirve: con
# podman-compose no incluye la línea "name:".
compose_project() {
  if [ -n "${COMPOSE_PROJECT_NAME:-}" ]; then
    echo "$COMPOSE_PROJECT_NAME"
  else
    basename "$PWD" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-'
  fi
}

# Override de producción (no está en git) según el motor: con Podman, compose.prod.podman.yaml;
# con Docker, compose.prod.yaml. Vacío si no hay ninguno. Con Podman no se usa compose.prod.yaml
# (su red int-lan, macvlan, no existe en rootless): si solo está ese, falla con un aviso.
prod_compose_file() {
  if [ "$CONTAINER_ENGINE" = podman ]; then
    if [ -f compose.prod.podman.yaml ]; then
      echo compose.prod.podman.yaml
    elif [ -f compose.prod.yaml ]; then
      echo "Hay compose.prod.yaml (Docker) pero falta compose.prod.podman.yaml: créalo (no está" >&2
      echo "en git) o usa CONTAINER_ENGINE=docker. En desarrollo, --dev." >&2
      return 1
    fi
  elif [ -f compose.prod.yaml ]; then
    echo compose.prod.yaml
  fi
}
