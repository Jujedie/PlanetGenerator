# Correspondance des chemins et des classes (lot V0.1)

Depuis ce lot, le standalone et l'add-on partagent un seul code, dans `addons/planet_generator/`. Le standalone (`src/scenes`, interface, outils de release) active le plugin et consomme ce code comme n'importe quel projet hôte. La branche `Addon` est obsolète.

## Fichiers déplacés

| Ancien chemin (`main`) | Nouveau chemin |
|---|---|
| `src/classes/classes_core/absolute_field_sampler.gd` | `addons/planet_generator/runtime/core/absolute_field_sampler.gd` |
| `src/classes/classes_core/generation_cancel_token.gd` | `addons/planet_generator/runtime/core/generation_cancel_token.gd` |
| `src/classes/classes_core/planet_grid_contract.gd` | `addons/planet_generator/runtime/core/planet_grid_contract.gd` |
| `src/classes/classes_core/tiled_physical_fields.gd` | `addons/planet_generator/runtime/core/tiled_physical_fields.gd` |
| `src/classes/classes_data/Biome.gd` | `addons/planet_generator/runtime/data/biome.gd` |
| `src/classes/classes_data/Ressource.gd` | `addons/planet_generator/runtime/data/resource_definition.gd` |
| `src/enum.gd` | `addons/planet_generator/runtime/data/planet_data.gd` |
| `src/scenes/planet_parameter_schema.gd` | `addons/planet_generator/runtime/data/parameter_schema.gd` |
| `src/classes/classes_gpu/gpu_context.gd` | `addons/planet_generator/runtime/gpu/gpu_context.gd` |
| `src/classes/classes_gpu/gpu_generation_worker.gd` | `addons/planet_generator/runtime/gpu/gpu_generation_worker.gd` |
| `src/classes/classes_gpu/hydrology_solver.gd` | `addons/planet_generator/runtime/gpu/hydrology_solver.gd` |
| `src/classes/classes_gpu/orchestrator.gd` | `addons/planet_generator/runtime/gpu/orchestrator.gd` |
| `src/classes/classes_io/cartographic_palette.gd` | `addons/planet_generator/runtime/io/cartographic_palette.gd` |
| `src/classes/classes_io/cartographic_renderer.gd` | `addons/planet_generator/runtime/io/cartographic_renderer.gd` |
| `src/classes/classes_io/department_normalizer.gd` | `addons/planet_generator/runtime/io/department_normalizer.gd` |
| `src/classes/classes_io/export_catalog.gd` | `addons/planet_generator/runtime/io/export_catalog.gd` |
| `src/classes/classes_io/exporter.gd` | `addons/planet_generator/runtime/io/exporter.gd` |
| `src/classes/classes_io/file_checksum_cache.gd` | `addons/planet_generator/runtime/io/file_checksum_cache.gd` |
| `src/classes/classes_io/global_drainage_router.gd` | `addons/planet_generator/runtime/io/global_drainage_router.gd` |
| `src/classes/classes_io/global_hydrology_context.gd` | `addons/planet_generator/runtime/io/global_hydrology_context.gd` |
| `src/classes/classes_io/hierarchy_builder.gd` | `addons/planet_generator/runtime/io/hierarchy_builder.gd` |
| `src/classes/classes_io/planetGenerator.gd` | `addons/planet_generator/runtime/io/planetGenerator.gd` |
| `src/classes/classes_io/planet_integrity_checker.gd` | `addons/planet_generator/runtime/io/planet_integrity_checker.gd` |
| `src/classes/classes_io/planet_manifest.gd` | `addons/planet_generator/runtime/io/planet_manifest.gd` |
| `src/classes/classes_io/planet_project.gd` | `addons/planet_generator/runtime/io/planet_project.gd` |
| `src/classes/classes_io/planet_templates.gd` | `addons/planet_generator/runtime/io/planet_templates.gd` |
| `src/classes/classes_io/tile_store.gd` | `addons/planet_generator/runtime/io/tile_store.gd` |
| `src/classes/classes_io/tile_window_reader.gd` | `addons/planet_generator/runtime/io/tile_window_reader.gd` |
| `src/classes/classes_io/tiled_dataset_manifest.gd` | `addons/planet_generator/runtime/io/tiled_dataset_manifest.gd` |
| `src/classes/classes_io/tiled_global_generator.gd` | `addons/planet_generator/runtime/io/tiled_global_generator.gd` |
| `src/classes/classes_io/tiled_global_simulation_pipeline.gd` | `addons/planet_generator/runtime/io/tiled_global_simulation_pipeline.gd` |
| `src/classes/classes_io/tiled_phase_gpu_runner.gd` | `addons/planet_generator/runtime/io/tiled_phase_gpu_runner.gd` |
| `shader/compute/**` | `addons/planet_generator/runtime/shaders/compute/**` (même arborescence) |
| `data/cartography/default_palette.json` | `addons/planet_generator/runtime/data/cartography/default_palette.json` |

## Fichiers venant de la branche `Addon`

`plugin.cfg`, `plugin.gd`, `public/` (API publique : `PlanetGeneratorService`, `PlanetGenerationSpec`, `PlanetGenerationTemplate`, `PlanetGenerationJob`, `PlanetGenerationResult`), `runtime/addon_info.gd`, `runtime/service/`, `runtime/io/runtime_data_writer.gd`, `runtime/io/runtime_data_reader.gd`, `examples/`, `tests/`, `docs/`, `README.md`, tous sous `addons/planet_generator/`.

## Restent dans le standalone

`src/scenes/*` (interface), `src/classes/classes_io/` pour `batch_generation_runner.gd`, `final_optimization_guard.gd`, `planet_map_crosshair.gd`, `release_candidate_runner.gd`, `release_stability_validator.gd`, `ui_polish.gd`, `ui_theme_manager.gd`, ainsi que `data/` (traductions, polices, images, scènes) et `tests/` (suite standalone). Ces classes gardent leur nom.

## Classes renommées

Le préfixe `PG` vient de l'add-on : il vit dans l'espace de noms global des projets hôtes.

| Ancien nom | Nouveau nom |
|---|---|
| `AbsoluteFieldSampler` | `PGAbsoluteFieldSampler` |
| `GenerationCancelToken` | `PGGenerationCancelToken` |
| `PlanetGridContract` | `PGPlanetGridContract` |
| `TiledPhysicalFields` | `PGTiledPhysicalFields` |
| `Biome` | `PGBiome` |
| `Ressource` | `PGResourceDefinition` |
| `GPUContext` | `PGGPUContext` |
| `GPUGenerationWorker` | `PGGPUGenerationWorker` |
| `HydrologySolver` | `PGHydrologySolver` |
| `GPUOrchestrator` | `PGGPUOrchestrator` |
| `CartographicPalette` | `PGCartographicPalette` |
| `CartographicRenderer` | `PGCartographicRenderer` |
| `DepartmentNormalizer` | `PGDepartmentNormalizer` |
| `ExportCatalog` | `PGExportCatalog` |
| `PlanetExporter` | `PGPlanetExporter` |
| `FileChecksumCache` | `PGFileChecksumCache` |
| `GlobalDrainageRouter` | `PGGlobalDrainageRouter` |
| `GlobalHydrologyContext` | `PGGlobalHydrologyContext` |
| `HierarchyBuilder` | `PGHierarchyBuilder` |
| `PlanetGenerator` | `PGPlanetGeneratorBackend` |
| `PlanetIntegrityChecker` | `PGPlanetIntegrityChecker` |
| `PlanetManifest` | `PGPlanetManifest` |
| `PlanetProject` | `PGPlanetProject` |
| `PlanetTemplates` | `PGPlanetTemplates` |
| `PlanetTileStore` | `PGPlanetTileStore` |
| `TileWindowReader` | `PGTileWindowReader` |
| `TiledDatasetManifest` | `PGTiledDatasetManifest` |
| `TiledGlobalGenerator` | `PGTiledGlobalGenerator` |
| `TiledGlobalSimulationPipeline` | `PGTiledGlobalSimulationPipeline` |
| `TiledPhaseGpuRunner` | `PGTiledPhaseGpuRunner` |
| `PlanetParameterSchema` | `PGParameterSchema` |
| `Enum` (autoload) | `PGPlanetData` (classe statique, plus d'autoload) |

## Orchestrateur découpé par phase

`runtime/gpu/orchestrator.gd` ne garde que l'initialisation GPU (shaders, textures, jeux d'uniformes), l'enchaînement des phases, le minutage, l'annulation et l'état partagé. Chaque phase vit dans `runtime/gpu/phases/<phase>_phase.gd`, se construit avec l'orchestrateur (`ctx`) et expose `run(params, w, h)`. Les méthodes publiques `run_<phase>_phase(...)` de l'orchestrateur restent disponibles et délèguent à ces fichiers.

| Phase (nom du minutage) | Fichier | Anciennes fonctions de `orchestrator.gd` |
|---|---|---|
| base_elevation | `runtime/gpu/phases/base_elevation_phase.gd` | `run_base_elevation_phase`, `_percentage_to_threshold` |
| crust_age | `runtime/gpu/phases/crust_age_phase.gd` | `run_crust_age_phase`, `_dispatch_jfa_pass`, `_dispatch_crust_age_finalize` |
| cratering | `runtime/gpu/phases/cratering_phase.gd` | `run_cratering_phase`, `_build_crater_descriptor_bytes`, `_crater_hash32`, `_crater_rand01` ; relief des mondes sans air et stériles dans `runtime/gpu/phases/dry_relief.gd` |
| pre_erosion_climate | `runtime/gpu/phases/pre_erosion_climate_phase.gd` | `run_pre_erosion_climate_phase` |
| erosion | `runtime/gpu/phases/erosion_phase.gd` | `run_erosion_phase`, `_dispatch_erosion_rainfall`, `_dispatch_erosion_flow`, `_dispatch_erosion_sediment`, `_dispatch_erosion_flux_accumulation` |
| final_climate | `runtime/gpu/phases/atmosphere_phase.gd` | `run_atmosphere_phase`, `_dispatch_temperature`, `_dispatch_precipitation`, `_dispatch_clouds` |
| water | `runtime/gpu/phases/water_phase.gd` | `run_water_phase`, `_dispatch_disabled_hydrology_clear`, `_upload_disabled_hydrology_defaults`, `_dispatch_water_fill`, `_dispatch_hydrology_water_color`, `_dispatch_river_sources`, `_dispatch_river_type_assign`, `_dispatch_river_classify` |
| ice_caps | `runtime/gpu/phases/ice_caps_phase.gd` | `run_ice_caps_phase`, `_dispatch_ice_caps` |
| biomes | `runtime/gpu/phases/biomes_phase.gd` | `run_biome_phase`, `_dispatch_biome_classify`, `_dispatch_biome_smooth` (4.3.0 : tout dans `run`) |
| land_regions | `runtime/gpu/phases/land_regions_phase.gd` | `run_region_phase`, `_dispatch_region_seed_placement`, `_dispatch_region_edge_cost`, `_create_region_growth_texture_set`, `_dispatch_region_growth_batch`, `_copy_region_textures`, `_create_region_cleanup_texture_set`, `_dispatch_region_cleanup_batch`, `_dispatch_region_finalize` |
| ocean_regions | `runtime/gpu/phases/ocean_regions_phase.gd` | `run_ocean_region_phase`, `_dispatch_ocean_region_seed_placement`, `_dispatch_ocean_region_edge_cost`, `_create_ocean_region_growth_texture_set`, `_dispatch_ocean_region_growth_batch`, `_copy_ocean_region_textures`, `_create_ocean_region_cleanup_texture_set`, `_dispatch_ocean_region_cleanup_batch`, `_dispatch_ocean_region_finalize` |
| (outils partagés) | `runtime/gpu/phases/administrative_common_phase.gd` | `_measure_partition_sizes_from_data`, `_measure_partition_sizes_from_sizes`, `_partition_percentile`, `_measure_normalized_partition_stats`, `_print_partition_stats`, `_create_growth_convergence_resources`, `_release_growth_convergence_resources`, `_read_growth_batch_status` |
| resources | `runtime/gpu/phases/resources_phase.gd` | `run_resources_phase`, `_dispatch_petrole`, `_dispatch_resources` |
| gas_giant | `runtime/gpu/phases/gas_giant_phase.gd` | `run_gas_giant_phase`, `_dispatch_gas_giant_velocity_init`, `_dispatch_gas_giant_dye_init`, `_dispatch_gas_giant_advection`, `_dispatch_gas_giant_final` |
| final_map | `runtime/gpu/phases/final_map_phase.gd` | `run_final_map_phase`, `_run_water_to_color_phase`, `_run_final_map_shader` |
