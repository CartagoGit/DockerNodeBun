#!/usr/bin/env python3
"""Refresca las referencias de version del README.md.

El README es la descripcion de Docker Hub. Si sus ejemplos apuntan a tags
viejos, quien copie el ejemplo se lleva un tag viejo (que sigue existiendo,
pero ya no es el vigente) y el Hub muestra una imagen que no es la actual.

Se actualiza:
  · los tags `v{X.Y.Z}_n{node}_b{bun}` -> el tag nuevo de ESA familia de
    Node (un tag de node 22 se mapea al nuevo de node 22, no al de node 26);
  · las versiones citadas en prosa (`26.3.1` -> `26.15.0`);
  · la tabla de matrices -> la del manifiesto vigente;
  · los `--build-arg NODE_DEFAULT_VERSION=` / `BUN_VERSION=`.

Uso:
    refresh-readme.py <matrices-nuevas.json> <matrices-anteriores.json> <X.Y.Z>
"""
import json
import re
import sys

README = "README.md"

# Cabecera de la tabla de matrices. Se ancla en ella (y no en "la primera
# tabla que empieza por `| `n`") porque el README tiene otra tabla de
# herramientas cuya primera fila tambien empieza por `| `n`.
CABECERA_TABLA = "| Matrix | Node | Bun | npm | fnm | Status |"
PATRON_TABLA = re.compile(
    r"^\| Matrix \| Node \| Bun \| npm \| fnm \| Status \|\n"
    r"^\|[-|]+\|\n"
    r"(?:^\| `n[^\n]*\n)+",
    re.M,
)


def die(message: str) -> None:
    print(f"::error::{message}", file=sys.stderr)
    raise SystemExit(1)


def main() -> None:
    if len(sys.argv) != 4:
        die("uso: refresh-readme.py <nuevas.json> <anteriores.json> <X.Y.Z>")
    nuevas = json.load(open(sys.argv[1], encoding="utf8"))
    anteriores = json.load(open(sys.argv[2], encoding="utf8"))
    version = sys.argv[3]

    if not nuevas:
        die("no hay matrices activas")

    # major de Node -> matriz vigente de esa familia
    por_major = {}
    for matriz in nuevas:
        por_major[int(matriz["node"].split(".")[0])] = matriz

    texto = open(README, encoding="utf8").read()
    original = texto

    # 1) Tags: v{X.Y.Z}_n{node}_b{bun} -> el tag nuevo de esa familia.
    def substitute_tag(match: re.Match) -> str:
        major = int(match.group(1))
        matriz = por_major.get(major)
        if matriz is None:
            return match.group(0)
        return f"v{version}_n{matriz['node']}_b{matriz['bun']}"

    texto = re.sub(
        r"v\d+\.\d+\.\d+_n(\d+)\.\d+\.\d+_b\d+\.\d+\.\d+",
        substitute_tag,
        texto,
    )

    # 2) Versiones citadas en prosa. Solo entre acentos graves: asi no se
    #    tocan numeros de otra cosa (la tabla se regenera entera despues).
    for matriz in anteriores:
        major = int(matriz["node"].split(".")[0])
        vigente = por_major.get(major)
        if vigente is None:
            continue
        texto = re.sub(
            rf"`{re.escape(matriz['node'])}`", f"`{vigente['node']}`", texto
        )
        texto = re.sub(
            rf"`{re.escape(matriz['bun'])}`", f"`{vigente['bun']}`", texto
        )

    # 3) Tabla de matrices: se regenera con las matrices activas. Va DESPUES
    #    de la sustitucion de prosa para que la prosa no la pise.
    filas = [CABECERA_TABLA, "|---|---|---|---|---|---|"]
    for matriz in nuevas:
        filas.append(
            f"| `{matriz['name']}` | `{matriz['node']}` | `{matriz['bun']}` "
            f"| `{matriz['npm']}` | `{matriz['fnm']}` | ✅ {matriz['description']} |"
        )
    tabla = "\n".join(filas) + "\n"

    if not PATRON_TABLA.search(texto):
        die("no se encontro la tabla de matrices en " + README)
    texto = PATRON_TABLA.sub(tabla, texto, count=1)

    # 4) Los --build-arg de los ejemplos de build.
    node_defecto = nuevas[-1]["node"]
    bun_defecto = nuevas[0]["bun"]
    texto = re.sub(
        r"(--build-arg NODE_DEFAULT_VERSION=)[0-9.]+", rf"\g<1>{node_defecto}", texto
    )
    texto = re.sub(r"(--build-arg BUN_VERSION=)[0-9.]+", rf"\g<1>{bun_defecto}", texto)

    if texto == original:
        print("::notice::el README ya estaba al dia")
        return
    open(README, "w", encoding="utf8").write(texto)
    print(f"::notice::README actualizado (tags v{version}_...)")


if __name__ == "__main__":
    main()
