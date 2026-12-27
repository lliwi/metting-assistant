#!/usr/bin/env bash
# Migra la base de datos de PostgreSQL 16 a PostgreSQL 18.
#
#   scripts/backup.sh                    # antes: copia de seguridad cifrada
#   scripts/upgrade-postgres.sh          # pide confirmación
#   scripts/upgrade-postgres.sh --yes    # sin preguntar
#   scripts/upgrade-postgres.sh --dev    # en desarrollo (como ./start.sh --dev)
#
# Los ficheros de datos de la 16 no sirven a la 18, así que se vuelcan y se restauran:
#   1. Para el servicio (la aplicación no está disponible durante la migración).
#   2. Arranca un PostgreSQL 16 temporal, sin red, sobre el volumen antiguo (postgres_data).
#   3. Arranca el PostgreSQL 18 de compose.yaml, con su volumen nuevo (postgres18_data).
#   4. Vuelca la 16 y restaura en la 18 en una sola transacción, sin ficheros intermedios.
#   5. Compara las filas de cada tabla y la versión del esquema; si no coinciden, se detiene.
#   6. Vuelve a arrancar el servicio con ./start.sh.
#
# El volumen antiguo no se modifica: es la vuelta atrás. Bórralo cuando hayas comprobado que
# todo funciona (el script indica el comando al terminar).
set -euo pipefail
# Que un error dentro de $(…) también detenga el script (la comparación de datos depende de ello).
shopt -s inherit_errexit
cd "$(dirname "$0")/.."

OLD_IMAGE="docker.io/library/postgres:16.16-alpine3.24"

yes=false
start_args=()
files=(-f compose.yaml)
dev=false
for arg in "$@"; do
  case "$arg" in
    --yes) yes=true ;;
    --dev)
      dev=true
      files+=(-f infra/compose/dev.yaml)
      start_args+=(--dev)
      ;;
    -h | --help)
      sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Argumento desconocido: $arg (usa --help)" >&2
      exit 2
      ;;
  esac
done
. scripts/engine.sh
if [ "$dev" = false ]; then
  prod_file="$(prod_compose_file)"
  if [ -n "$prod_file" ]; then files+=(-f "$prod_file"); fi
fi
compose() { "$CONTAINER_ENGINE" compose "${files[@]}" "$@"; }

# Valor de una variable en .env (vacío si no está).
env_value() {
  { grep -E "^$1=" .env 2>/dev/null || true; } | tail -1 | cut -d= -f2- \
    | sed -e "s/^['\"]//" -e "s/['\"]$//"
}

[ -f .env ] || { echo "Falta .env." >&2; exit 1; }
DB_USER="$(env_value POSTGRES_USER)"; DB_USER="${DB_USER:-metting}"
DB_NAME="$(env_value POSTGRES_DB)"; DB_NAME="${DB_NAME:-metting}"

project="$(compose_project)"
[ -n "$project" ] || { echo "No se puede saber el nombre del proyecto de Compose." >&2; exit 1; }
OLD_VOLUME="${project}_postgres_data"
NEW_VOLUME="${project}_postgres18_data"
TEMP="${project}-postgres16-upgrade"

if ! "$CONTAINER_ENGINE" volume inspect "$OLD_VOLUME" >/dev/null 2>&1; then
  echo "No hay datos de PostgreSQL 16 ($OLD_VOLUME): nada que migrar."
  exit 0
fi
if "$CONTAINER_ENGINE" volume inspect "$NEW_VOLUME" >/dev/null 2>&1; then
  cat >&2 <<EOF
El volumen de PostgreSQL 18 ($NEW_VOLUME) ya existe: la migración ya se hizo o quedó a medias.
Si estás seguro de que está vacío o incompleto (los datos buenos siguen en $OLD_VOLUME):
  ./start.sh stop && $CONTAINER_ENGINE volume rm $NEW_VOLUME
y vuelve a ejecutar este script.
EOF
  exit 1
fi

echo "Se migrará la base de datos de PostgreSQL 16 ($OLD_VOLUME) a PostgreSQL 18 ($NEW_VOLUME)."
echo "El servicio estará parado mientras dura (minutos, según el tamaño de la base de datos)."
echo "Haz antes una copia con scripts/backup.sh si no la tienes."
if [ "$yes" = false ]; then
  read -r -p "¿Continuar? [s/N] " answer
  case "$answer" in s | S | si | sí | Sí | SI) ;; *) echo "Cancelado."; exit 1 ;; esac
fi

cleanup() { "$CONTAINER_ENGINE" rm -f "$TEMP" >/dev/null 2>&1 || true; }
trap cleanup EXIT
on_error() {
  cat >&2 <<EOF

La migración ha fallado. Los datos de PostgreSQL 16 siguen intactos en $OLD_VOLUME.
Para volver a la versión anterior: restaura compose.yaml de antes de la migración
(git checkout <commit anterior> -- compose.yaml), ./start.sh stop,
$CONTAINER_ENGINE volume rm $NEW_VOLUME y ./start.sh.
EOF
}
trap on_error ERR

wait_ready() {  # $@: comando que ejecuta pg_isready
  for _ in $(seq 1 60); do
    if "$@" pg_isready -q -U "$DB_USER" -d "$DB_NAME" 2>/dev/null; then return 0; fi
    sleep 2
  done
  echo "PostgreSQL no responde." >&2
  return 1
}

# Filas de cada tabla y versión del esquema, en un formato comparable.
COUNT_SQL="
SELECT format('SELECT %L || '' '' || count(*) FROM %I.%I;', table_name, table_schema, table_name)
FROM information_schema.tables
WHERE table_schema = 'public' AND table_type = 'BASE TABLE' ORDER BY table_name"
counts() {  # $@: comando que ejecuta psql
  "$@" psql -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -qAt -c "$COUNT_SQL" \
    | "$@" psql -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -qAt
  "$@" psql -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -qAt \
    -c "SELECT 'alembic ' || version_num FROM alembic_version"
}

echo "1/6 Parando el servicio…"
compose --profile "*" stop

echo "2/6 PostgreSQL 16 temporal sobre $OLD_VOLUME…"
"$CONTAINER_ENGINE" run -d --name "$TEMP" --network none \
  -v "$OLD_VOLUME":/var/lib/postgresql/data \
  -e POSTGRES_PASSWORD=unused "$OLD_IMAGE" >/dev/null
old=("$CONTAINER_ENGINE" exec -i "$TEMP")
wait_ready "${old[@]}"
echo "    $("${old[@]}" postgres --version)"

echo "3/6 PostgreSQL 18 de compose.yaml…"
compose up -d --wait postgres
new=("$CONTAINER_ENGINE" compose "${files[@]}" exec -T postgres)
wait_ready "${new[@]}"
version="$("${new[@]}" postgres --version)"
echo "    $version"
case "$version" in
  *" 18."*) ;;
  *) echo "compose.yaml no usa PostgreSQL 18 ($version)." >&2; exit 1 ;;
esac

echo "4/6 Copiando los datos (volcado de la 16 → restauración en la 18)…"
"${old[@]}" pg_dump -U "$DB_USER" -d "$DB_NAME" -Fc \
  | "${new[@]}" pg_restore -U "$DB_USER" -d "$DB_NAME" --no-owner --exit-on-error \
      --single-transaction
"${new[@]}" vacuumdb -U "$DB_USER" -d "$DB_NAME" --analyze-only --quiet

echo "5/6 Comprobando…"
old_counts="$(counts "${old[@]}")"
new_counts="$(counts "${new[@]}")"
# Sin filas por tabla la comparación no comprobaría nada.
if [ "$(echo "$old_counts" | grep -vc '^alembic ')" -lt 1 ]; then
  echo "No se han podido contar las filas de la base de datos." >&2
  false
fi
if [ "$old_counts" != "$new_counts" ]; then
  echo "Los datos no coinciden (16 ↔ 18):" >&2
  diff <(echo "$old_counts") <(echo "$new_counts") >&2 || true
  compose stop postgres
  false
fi
echo "$new_counts" | sed 's/^/    /'
cleanup

echo "6/6 Arrancando el servicio…"
trap - ERR
./start.sh "${start_args[@]}"

cat <<EOF

Migración completada: la aplicación usa PostgreSQL 18.
Cuando hayas comprobado que todo está bien, libera el espacio de la versión 16:
  $CONTAINER_ENGINE volume rm $OLD_VOLUME
EOF
