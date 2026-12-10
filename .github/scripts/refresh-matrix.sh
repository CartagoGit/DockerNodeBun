#!/usr/bin/env bash
# Auto-refresco del manifesto de matrices (.github/matrices.yml).
#
# Qué hace:
#   1. Resuelve la última versión publicada de Node (una por familia
#      declarada en `nodeFamilies`), de bun, de fnm y de npm.
#   2. Calcula la matriz `active` de cada familia.
#   3. Si el manifiesto ya está al día, sale sin tocar nada (idempotente).
#   4. Si no: escribe el manifiesto + los ARG del Dockerfile, bumpea el
#      contador X.Y.Z, y (con PUBLISH=1) commitea, pushea, taguea y pide
#      la publicación de las imágenes.
#
# Por qué bumpea el contador SIEMPRE (y no solo cuando cambia el runtime):
# el tag de la imagen es v{X.Y.Z}_n{node}_b{bun}: si solo cambian fnm o
# npm, el nombre de la matriz NO cambia y el tag sería el mismo que el
# ya publicado en DockerHub (que se salta por idempotencia). Subir Z
# garantiza un tag nuevo -> una imagen nueva.
#
# Uso:
#   PUBLISH=0 bash .github/scripts/refresh-matrix.sh   # dry-run: solo informa
#   PUBLISH=1 bash .github/scripts/refresh-matrix.sh   # escribe y publica
#
# Variables de entorno:
#   PUBLISH      1 = commit + push + tag + dispatch. 0 = dry-run.
#   MAX_RETIRED  cuántas matrices `deprecated` se conservan (por defecto 10).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

MANIFEST=".github/matrices.yml"
DOCKERFILE="Dockerfile"
PUBLISH="${PUBLISH:-0}"
MAX_RETIRED="${MAX_RETIRED:-10}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

note() { printf '::notice::%s\n' "$*"; }
err()  { printf '::error::%s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "falta la herramienta '$1'"; }

need curl
need jq
need yq
need git
need python3

# ── Modo `--readme-only` ────────────────────────────────────────────────────
#
# Refresca SOLO el README (los tags, la tabla y los --build-arg) con el
# estado vigente del manifiesto y el contador X.Y.Z del Dockerfile. No
# toca la red ni publica nada: es el comando de mantenimiento para dejar
# la descripcion de Docker Hub al dia tras un bump manual.
if [ "${1:-}" = "--readme-only" ]; then
    README_VERSION="$(sed -n -E 's/^ARG VERSION=([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' \
        "$DOCKERFILE" | head -n1)"
    [ -n "$README_VERSION" ] || die "no se encontro 'ARG VERSION' en $DOCKERFILE"
    yq eval -o=json '[.matrices[] | select(.status == "active")]' "$MANIFEST" \
        > "$WORK/active.json"
    yq eval -o=json '.matrices' "$MANIFEST" > "$WORK/current.json"
    python3 .github/scripts/refresh-readme.py \
        "$WORK/active.json" "$WORK/current.json" "$README_VERSION"
    git --no-pager diff --stat README.md
    exit 0
fi

# ── Resolver versiones ──────────────────────────────────────────────────────

# Node: el índice oficial trae todas las releases, de la más nueva a la más
# vieja. `startswith("v<major>.")` acota a esa major sin colarse con otra.
node_latest() {
    # El índice oficial usa el prefijo "v" (v22.24.0); el manifiesto lo
    # guarda sin él (22.24.0), así que se quita.
    jq -r --arg major "$1" '
        [ .[] | select(.version | startswith("v" + $major + ".")) ][0].version
        | ltrimstr("v") // empty
    ' "$WORK/node-index.json"
}

# bun y fnm: releases de GitHub. Solo versiones estables (3 segmentos);
# las pre-releases (1.5.0-beta.1) no entran.
github_latest() {
    local repo="$1" prefix="$2"
    curl -fsSL --retry 3 --max-time 60 \
        "https://api.github.com/repos/${repo}/releases?per_page=100" \
        | jq -r --arg prefix "$prefix" '
            [ .[]
              | .tag_name
              | select(startswith($prefix))
              | ltrimstr($prefix)
              | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) ]
            | sort_by(split(".") | map(tonumber))
            | last // empty
        '
}

# npm: el registry publica las dist-tags; `latest-<major>` para majors
# antiguos y `next-<major>` para los recientes (npm 10/11/12).
npm_latest() {
    # OJO: `."latest-" + $major` concatena el NOMBRE de la clave, no su
    # valor. Hay que indexar: .["latest-" + $major].
    jq -r --arg major "$1" '
        .["latest-" + $major] // .["next-" + $major] // empty
    ' <<<"$NPM_DIST_TAGS"
}

note "resolviendo versiones..."
curl -fsSL --retry 3 --max-time 60 \
    https://nodejs.org/dist/index.json -o "$WORK/node-index.json"
NPM_DIST_TAGS="$(curl -fsSL --retry 3 --max-time 60 \
    https://registry.npmjs.org/-/package/npm/dist-tags)"

BUN_VERSION="$(github_latest oven-sh/bun 'bun-v')"
FNM_VERSION="$(github_latest Schniz/fnm 'v')"
[ -n "$BUN_VERSION" ] || die "no se pudo resolver la version de bun"
[ -n "$FNM_VERSION" ] || die "no se pudo resolver la version de fnm"

# ── Calcular la matriz activa de cada familia ──────────────────────────────

# Las familias se leen con yq -> JSON -> jq: `yq` no interpola strings
# y jq ya sabe escapar tabs y saltos de linea en el formato TSV.
FAMILIES_JSON="$(yq eval -o=json '.nodeFamilies' "$MANIFEST")"
if [ "$FAMILIES_JSON" = "null" ] \
   || [ "$(printf '%s' "$FAMILIES_JSON" | jq -r 'if type == "array" then length else 0 end')" = "0" ]; then
    # Manifiesto antiguo (sin `nodeFamilies`): las familias se derivan de
    # las matrices activas. El npm se deduce de su major.
    note "el manifiesto no declara nodeFamilies: se derivan de las matrices activas"
    FAMILIES_JSON="$(yq eval -o=json '[.matrices[] | select(.status == "active")]' "$MANIFEST" \
        | jq -c '[ .[]
                 | { major: (.node | split(".")[0] | tonumber),
                     npmMajor: (.npm | split(".")[0] | tonumber),
                     description: .description } ]
                 | unique_by(.major)
                 | sort_by(.major)')"
fi

printf '%s' "$FAMILIES_JSON" \
    | jq -r '.[] | [.major, .npmMajor, .description] | @tsv' \
    > "$WORK/families.tsv"
[ -s "$WORK/families.tsv" ] || die "el manifiesto no declara nodeFamilies"

: > "$WORK/resolved.tsv"
while IFS=$'\t' read -r major npm_major description; do
    [ -n "${major:-}" ] || continue
    node="$(node_latest "$major")"
    [ -n "$node" ] || die "no hay ninguna release de Node para la major $major"
    npm="$(npm_latest "$npm_major")"
    [ -n "$npm" ] || die "no hay npm publicado para el major $npm_major"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$major" "$node" "$BUN_VERSION" "$FNM_VERSION" "$npm" "$description" \
        >> "$WORK/resolved.tsv"
done < "$WORK/families.tsv"

DESIRED_ACTIVE="$(jq -R -s -c '
    split("\n")
    | map(select(length > 0))
    | map(split("\t"))
    | map({ name: ("n" + .[1] + "_b" + .[2]),
            status: "active",
            node: .[1],
            bun: .[2],
            fnm: .[3],
            npm: .[4],
            description: .[5] })
' < "$WORK/resolved.tsv")"

CURRENT_ACTIVE="$(yq eval -o=json '[.matrices[] | select(.status == "active")]' "$MANIFEST")"
CURRENT_RETIRED="$(yq eval -o=json '[.matrices[] | select(.status == "deprecated")]' "$MANIFEST")"
# Estado previo completo (para saber que versiones القديمةAppearance en el README)
CURRENT_ALL="$(yq eval -o=json '.matrices' "$MANIFEST")"

normalize() { jq -cS 'sort_by(.name)'; }

if [ "$(printf '%s' "$DESIRED_ACTIVE" | normalize)" = \
     "$(printf '%s' "$CURRENT_ACTIVE" | normalize)" ]; then
    note "el manifiesto ya esta al dia: no hay nada que refrescar"
    exit 0
fi

# ── Decidir el bump del contador X.Y.Z ─────────────────────────────────────

CURRENT_MAJORS="$(printf '%s' "$CURRENT_ACTIVE" | jq -r '.[].node | split(".")[0]' | sort -u)"
DESIRED_MAJORS="$(printf '%s' "$DESIRED_ACTIVE" | jq -r '.[].node | split(".")[0]' | sort -u)"
NEW_MAJOR="$(comm -13 \
    <(printf '%s\n' "$CURRENT_MAJORS") \
    <(printf '%s\n' "$DESIRED_MAJORS") | head -n1)"

CURRENT_VERSION="$(sed -n -E 's/^ARG VERSION=([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' \
    "$DOCKERFILE" | head -n1)"
[ -n "$CURRENT_VERSION" ] || die "no se encontro 'ARG VERSION' en $DOCKERFILE"

IFS='.' read -r V_X V_Y V_Z <<<"$CURRENT_VERSION"
if [ -n "$NEW_MAJOR" ]; then
    # Matriz nueva en paralelo = feature compatible => minor (VERSIONING.md).
    NEW_VERSION="$V_X.$((V_Y + 1)).0"
    BUMP_KIND="minor"
    BUMP_REASON="familia nueva de Node (major ${NEW_MAJOR}) en paralelo"
else
    NEW_VERSION="$V_X.$V_Y.$((V_Z + 1))"
    BUMP_KIND="patch"
    BUMP_REASON="refresco de runtime (node/bun/fnm/npm)"
fi

DEFAULT_ROW="$(printf '%s' "$DESIRED_ACTIVE" \
    | jq -c 'sort_by(.node | split(".") | map(tonumber)) | last')"
DEFAULT_NODE="$(printf '%s' "$DEFAULT_ROW" | jq -r '.node')"
DEFAULT_NPM="$(printf '%s' "$DEFAULT_ROW" | jq -r '.npm')"

# ── Preflight: los artefactos tienen que existir ANTES de publicar ─────────

check_url() {
    local url="$1" code
    code="$(curl -sIL --max-time 45 -o /dev/null -w '%{http_code}' "$url" || true)"
    [ "$code" = "200" ] || die "preflight fallido (HTTP $code): $url"
}

note "preflight de los artefactos..."
while IFS=$'\t' read -r major node bun fnm npm description; do
    [ -n "${major:-}" ] || continue
    check_url "https://nodejs.org/dist/v${node}/node-v${node}-linux-x64.tar.xz"
    check_url "https://registry.npmjs.org/npm/${npm}"
done < "$WORK/resolved.tsv"
check_url "https://github.com/oven-sh/bun/releases/download/bun-v${BUN_VERSION}/bun-linux-x64.zip"
check_url "https://github.com/oven-sh/bun/releases/download/bun-v${BUN_VERSION}/bun-linux-x64-baseline.zip"
check_url "https://github.com/Schniz/fnm/releases/download/v${FNM_VERSION}/fnm-linux.zip"

# ── Escribir el manifiesto y el Dockerfile ──────────────────────────────────

PRUNED_RETIRED="$(printf '%s' "$CURRENT_RETIRED" \
    | jq -c --argjson max "$MAX_RETIRED" 'if length > $max then .[-$max:] else . end')"

# Una matriz activa cuya familia ya no esta declarada (alguien quito la
# familia de `nodeFamilies`) pasa a deprecated: no se borra del manifiesto
# (la imagen sigue en DockerHub y puede que alguien la consuma).
DESIRED_MAJORS_JSON="$(printf '%s' "$DESIRED_ACTIVE" \
    | jq -c '[.[].node | split(".")[0]] | unique')"
ORPHAN_ACTIVE="$(printf '%s' "$CURRENT_ACTIVE" | jq -c --argjson majors "$DESIRED_MAJORS_JSON" '
    [ .[]
      | . as $e
      | select(($majors | index($e.node | split(".")[0])) == null)
      | .status = "deprecated" ]')"

if [ "$(printf '%s' "$ORPHAN_ACTIVE" | jq -r 'length')" != "0" ]; then
    note "matrices que se retiran a deprecated: $(printf '%s' "$ORPHAN_ACTIVE" | jq -r '[.[].name] | join(", ")')"
    PRUNED_RETIRED="$(jq -c -n --argjson a "$PRUNED_RETIRED" --argjson b "$ORPHAN_ACTIVE" '$a + $b')"
    PRUNED_RETIRED="$(printf '%s' "$PRUNED_RETIRED" \
        | jq -c --argjson max "$MAX_RETIRED" 'if length > $max then .[-$max:] else . end')"
fi

# El manifiesto se reescribe entero: la cabecera (los comentarios) se
# conserva tal cual y el cuerpo se genera. Se genera a mano (y no con
# `yq -i`) porque yq deja los mapas en estilo flujo JSON, que es ilegible
# en un fichero que se edita a mano.
awk '/^[A-Za-z_][A-Za-z0-9_-]*:/ { exit } { print }' "$MANIFEST" > "$WORK/header.txt"

{
    printf 'nodeFamilies:\n'
    printf '%s' "$FAMILIES_JSON" | jq -r '.[] |
        "  - major: \(.major)\n" +
        "    npmMajor: \(.npmMajor)\n" +
        "    description: \"\(.description)\"\n"'

    printf 'matrices:\n'
    printf '%s' "$DESIRED_ACTIVE" | jq -r '.[] |
        "  - name: \(.name)\n" +
        "    status: \(.status)\n" +
        "    node: \(.node)\n" +
        "    bun: \(.bun)\n" +
        "    fnm: \(.fnm)\n" +
        "    npm: \(.npm)\n" +
        "    description: \"\(.description)\"\n"'
    printf '%s' "$PRUNED_RETIRED" | jq -r '.[] |
        "  - name: \(.name)\n" +
        "    status: \(.status)\n" +
        "    node: \(.node)\n" +
        "    bun: \(.bun)\n" +
        "    fnm: \(.fnm)\n" +
        "    npm: \(.npm)\n" +
        "    description: \"\(.description)\"\n"'
} | sed -e '${/^$/d}' > "$WORK/body.txt"

cat "$WORK/header.txt" "$WORK/body.txt" > "$MANIFEST"

# El README es la descripcion de Docker Hub: sus ejemplos tienen que apuntar
# a los tags nuevos.
printf '%s' "$DESIRED_ACTIVE" > "$WORK/active.json"
printf '%s' "$CURRENT_ALL" > "$WORK/current.json"
python3 .github/scripts/refresh-readme.py \
    "$WORK/active.json" "$WORK/current.json" "$NEW_VERSION"

sed -i -E "s|^ARG VERSION=.*$|ARG VERSION=${NEW_VERSION}|" "$DOCKERFILE"
sed -i -E "s|^ARG NODE_DEFAULT_VERSION=.*$|ARG NODE_DEFAULT_VERSION=${DEFAULT_NODE}|" "$DOCKERFILE"
sed -i -E "s|^ARG BUN_VERSION=.*$|ARG BUN_VERSION=${BUN_VERSION}|" "$DOCKERFILE"
sed -i -E "s|^ARG FNM_VERSION=.*$|ARG FNM_VERSION=${FNM_VERSION}|" "$DOCKERFILE"
sed -i -E "s|^ARG NPM_VERSION=.*$|ARG NPM_VERSION=${DEFAULT_NPM}|" "$DOCKERFILE"

SUMMARY="### Refresco de matrices: v${CURRENT_VERSION} -> v${NEW_VERSION} (${BUMP_KIND})
${BUMP_REASON}.

| familia | node | bun | fnm | npm |
|---|---|---|---|---|
$(printf '%s' "$DESIRED_ACTIVE" | jq -r '.[] | "| \(.description) | \(.node) | \(.bun) | \(.fnm) | \(.npm) |"')
"
printf '%s' "$SUMMARY" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

printf '%s\n' "$SUMMARY"
note "manifiesto actualizado (dry-run: no se ha commiteado nada)"

if [ "$PUBLISH" != "1" ]; then
    git --no-pager diff --stat
    exit 0
fi

# ── Publicar ────────────────────────────────────────────────────────────────

git add -A
git commit -q -F - <<COMMIT_MSG
chore(matrices): refresco de runtimes (v${NEW_VERSION})

Node/bun/fnm/npm actualizados a las ultimas versiones publicadas:
$(printf '%s' "$DESIRED_ACTIVE" | jq -r '.[] | "- \(.description): node \(.node), bun \(.bun), fnm \(.fnm), npm \(.npm)"')

Bump ${BUMP_KIND} de X.Y.Z: ${BUMP_REASON}.
El contador sube siempre: el tag de la imagen es v{X.Y.Z}_n{node}_b{bun},
asi que si solo cambian fnm o npm el nombre de la matriz no cambia y el
tag seria el mismo que el ya publicado (que se salta por idempotencia).

Refresco automatico: .github/workflows/auto-update-matrix.yml
COMMIT_MSG

git push origin HEAD:main || {
    note "el push directo ha fallado; reintentando con rebase"
    git fetch origin main
    git rebase origin/main || { git rebase --abort; die "conflicto al rebasar sobre main"; }
    git push origin HEAD:main
}

TRIGGER_TAG="v${NEW_VERSION}"
if git ls-remote --exit-code --tags origin "refs/tags/${TRIGGER_TAG}" >/dev/null 2>&1; then
    note "el tag ${TRIGGER_TAG} ya existe: no se mueve"
else
    git tag -a "$TRIGGER_TAG" -m "Release ${NEW_VERSION}: refresco de matrices (${BUMP_KIND})"
    git push origin "refs/tags/${TRIGGER_TAG}"
fi

# Un push hecho con GITHUB_TOKEN no dispara workflows: por eso la
# publicacion se pide explicitamente con `gh workflow run`.
note "pidiendo la publicacion de ${TRIGGER_TAG}"
gh workflow run docker-hub-update.yml --ref main -f "tag_name=${TRIGGER_TAG}"
note "publicacion pedida: ${TRIGGER_TAG}"

# La descripcion de Docker Hub sale del README, y su workflow salta con un
# push a main que toque README.md: ese push no lo dispara nadie (GITHUB_TOKEN).
if git show --name-only --format= HEAD | grep -qx 'README.md'; then
    note "pidiendo la actualizacion de la descripcion de Docker Hub"
    gh workflow run update-dockerhub-description.yml --ref main
fi
