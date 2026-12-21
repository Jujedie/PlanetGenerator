#!/usr/bin/env bash
# Archive de l'add-on, au format attendu par la Godot Asset Library et par les
# releases GitHub : `addons/planet_generator/` à la racine du zip.
#
#   tools/release/package_addon.sh <version> <dossier-de-sortie> [dossier-bin]
#
# Le contenu vient de `git archive HEAD`, donc il respecte `export-ignore`
# (.gitattributes : tests et exemples de dev exclus). Le troisième argument est
# un dossier contenant la bibliothèque native compilée (ajoutée dans bin/ avec
# son .gdextension) ; sans lui, l'add-on retombe sur le GDScript, plus lent.
set -euo pipefail

version="${1:?version manquante (ex. 4.0.0)}"
outdir="${2:?dossier de sortie manquant}"
bindir="${3:-}"

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mkdir -p "$outdir"
outdir="$(cd "$outdir" && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

git -C "$repo" archive --format=tar HEAD addons/planet_generator | tar -x -C "$stage"
cp "$repo/LICENSE" "$stage/addons/planet_generator/LICENSE"

if [ -n "$bindir" ]; then
	mkdir -p "$stage/addons/planet_generator/bin"
	cp -r "$bindir"/. "$stage/addons/planet_generator/bin/"
fi

zip_path="$outdir/planet-generator-addon-$version.zip"
rm -f "$zip_path"
(cd "$stage" && python3 -c "
import os, sys, zipfile
with zipfile.ZipFile(sys.argv[1], 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for root, dirs, files in os.walk('addons'):
        dirs.sort()
        for name in sorted(files):
            z.write(os.path.join(root, name))
" "$zip_path")
echo "$zip_path"
