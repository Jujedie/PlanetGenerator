#!/usr/bin/env bash
# Lance Godot sous un serveur X virtuel avec le pilote Vulkan logiciel de Mesa
# (lavapipe). `--headless` seul ne fournit pas de RenderingDevice, or tout le
# pipeline de génération repose sur des compute shaders.
# GODOT_BIN désigne l'exécutable Godot (défaut : godot dans le PATH).
set -euo pipefail
exec xvfb-run -a -s "-screen 0 1600x900x24" "${GODOT_BIN:-godot}" --rendering-driver vulkan "$@"
