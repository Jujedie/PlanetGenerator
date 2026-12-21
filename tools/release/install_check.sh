#!/usr/bin/env bash
# Installe une archive de l'add-on dans un projet Godot vierge et génère une
# planète (lot L15).
#
#   GODOT_BIN=/chemin/godot tools/release/install_check.sh <archive.zip> [--native]
#
# Utilise tools/ci/godot_xvfb.sh (Vulkan logiciel) sauf si NO_XVFB=1.
set -euo pipefail

archive="$(realpath "${1:?archive manquante}")"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cp -r "$repo/tools/release/smoke_project/." "$work/"
python3 -I -c "import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$archive" "$work"
test -f "$work/addons/planet_generator/plugin.cfg"

if [ "${2:-}" = "--native" ]; then
	export PG_EXPECT_NATIVE=1
fi

if [ "${NO_XVFB:-0}" = "1" ]; then
	run=("${GODOT_BIN:-godot}" --rendering-driver vulkan)
else
	run=("$repo/tools/ci/godot_xvfb.sh")
fi

# Premier import : construit le cache des classes globales et des UID.
"${run[@]}" --audio-driver Dummy --path "$work" --import > "$work/import_1.log" 2>&1 || true
"${run[@]}" --audio-driver Dummy --path "$work" --import > "$work/import_2.log" 2>&1
if grep -E "SCRIPT ERROR|Parse Error|Compile Error" "$work"/import_*.log; then
	echo "Erreurs d'analyse pendant l'import" >&2
	exit 1
fi

"${run[@]}" --audio-driver Dummy --path "$work" 2>&1 | tee "$work/run.log"
grep -q "INSTALL_CHECK PASS" "$work/run.log"
