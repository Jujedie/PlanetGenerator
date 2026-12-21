# Planet Generator Addon — Changelog

## Non publié — lot L13 (rendu de la carte finale et géantes gazeuses)
- `final_map` : relief ombré en pentes physiques (m/m, taille réelle des cellules et rayon réel, plus aucun pas relatif à la largeur de l'image), ombrage multidirectionnel à quatre azimuts pondérés, occlusion ambiante légère, ombrage bathymétrique qui s'efface avec la profondeur.
- Petites cuvettes inondées (moins d'environ 40 km², audit V3) rendues en zones humides ; lacs d'eau douce plus sombres que les hauts-fonds côtiers. La donnée `water_mask` est inchangée.
- Terres polaires froides et sèches en gravier gris (désert polaire) au lieu d'un sable beige ; calotte de glace terrestre dès -6/-15 °C.
- Nouveau contrat d'éclairage partagé `runtime/shaders/common/surface_lighting.glslinc` (soleil nord-ouest 45°, ombre portée des nuages, composition) et `PGSurfaceCompositor` (`final_composite_clouds.glsl`) : compose `final_map` avec une couche de nuages RGBA8 en alpha droit et leurs ombres. Prévu pour les nuages au runtime (lot L17).
- Géantes gazeuses : jets zonaux symétriques dont le nombre suit l'échelle de Rhines (rotation `rotation_period_hours`, rayon), vortex durables (grand anticyclone, ovales blancs) tournant selon l'hémisphère, régime polaire distinct, palette pilotée par `avg_temperature`.

## Non publié — lot L13 (export de la hauteur)
- Presets `complete`/`development` (or `custom` keys `heightmap_16`, `heightmap_exr`) export the surface elevation as `heightmaps/heightmap_16.png` (16-bit greyscale, quantized with `heightmaps/heightmap_16.json`, ≤ 0.5 m error) and `heightmaps/heightmap.exr` (float32 metres). Never for gas giants.
- `PlanetGenerationResult.has_heightmap()`, `get_heightmap_paths()`, `get_heightmap_metadata()`, `load_heightmap_image()`; capability `heightmap_export`.
- New `PGHeightmapCodec` (16-bit PNG encoder/decoder; Godot's `Image` only handles 8-bit PNG).

## Non publié — lot L8 (grands rayons à cellule fixe de 1 km²)
- Planet radius now goes up to 12 742 km (twice the Earth). A cell always covers 1 km², so the grid follows the radius (Earth: 31 939 × 15 970 cells).
- Beyond the monolithic envelope (~1630 km), generation is tiled: the unchanged monolithic pipeline runs on a grid k times coarser (Mars k=3, Earth k=6), then 2048² tiles of 1 km² cells are derived on the GPU (`tiled_detail_*.glsl`) and stored on disk. Ocean ratio exact via a global height histogram, sink-free D8 drainage that follows the coarse drainage tree, results independent of the tile size.
- `force_tiled_generation` routes a planet that fits the monolithic envelope through the tiled path (comparisons, tests). The experimental tiled simulator (5 simplified shaders, `PGGlobalHydrologyContext`, `PGGlobalDrainageRouter`) is removed.
- Manifests publish surface gravity, escape velocity and mass (`PGPlanetPhysics`).

## Non publié — lot L5 (infrastructure GPU)
- Shaders and compute pipelines are now cached on the shared RenderingDevice and reused by every following generation (batch, add-on jobs); `PlanetGeneratorServiceRuntime.release_gpu_cache()` and `PGGPUContext.release_persistent_resources()` free them explicitly, and the worker shutdown frees them before the device.
- The performance report publishes real GPU time per phase (`gpu_phase_ms`, `gpu_timing`) measured with `RenderingDevice.capture_timestamp`; `phase_enqueue_and_cpu_ms` keeps the CPU-side enqueue times.
- New leveled logger `PGLog` (error, warning, info, debug). Default is `warning` in host projects, `info` in the standalone (`planet_generator/logging/level`), overridable with `PG_LOG_LEVEL` or `PlanetGeneratorServiceRuntime.set_log_level()`.
- New shared dispatch API in `PGGPUContext`: `begin_compute()` batches several dispatches in one compute list with barriers, `pack_push_constants()`, `get_or_create_uniform_set()`, `read_buffer()`. Phases are not migrated yet.

## 3.1.0-addon.1
- Synchronized the generation core with standalone Planet Generator 3.1.0 (`76c1513c49539716f541dac67294ce29479b57de`).
- Added explicit disabled-hydrology GPU initialization for airless/sterile worlds, with CPU fallback.
- Added dry-relief topography/cartography remapping so waterless negative elevations remain land-colored.
- Ported irregular anisotropic mineral-lens/vein morphology and corrected resource planet-type selection.
- Ported preset-aware export stage planning, stale-output pruning, paired river conversion and reduced readbacks.
- Reused the authoritative water mask across administrative phases.
- Updated integrity validation for export presets and canonical disabled-hydrology values.
- Added an addon-native airless/resource regression scene.
- Preserved API v2, runtime query datasets/getters, standalone preset import and exact-output support.

## 3.0.0-addon.8
- Added complete embedded addon documentation.
- Added complete 56-parameter reference.
- Documented all 116 resource-related maps and addon-side export configuration.
- Added complete-resource-export and runtime-query examples.
- Clarified projection, output policy, standalone preset overrides, testing and migration.
- Public API remains version 2.

## 3.0.0-addon.7
- Fixed climate GPU texture lifetime so `temperature_c` and `precipitation` persist correctly.
- Added climate export regression coverage.

## 3.0.0-addon.6
- Added real end-to-end generation test using a standalone `.planetGeneratorParam`.

## 3.0.0-addon.5
- Made `PlanetGeneratorService` a real global `class_name`.
- Moved stateful runtime to the separate `PlanetGeneratorServiceRuntime` autoload.

## 3.0.0-addon.4
- Added persisted runtime query data and typed per-cell getters.

## 3.0.0-addon.3
- Added standalone preset import and safe exact output directories.

## 3.0.0-addon.1–2
- Initial Milestone 9 extraction and packaging/test fixes.
