# Planet Generator — Godot Addon

**Version:** `4.2.0` · **API:** `2` · **Godot:** `4.7+`

GPU procedural planet-generation addon for use inside other Godot projects.

This folder is the single source of the generator: the Planet Generator standalone application (repository root) enables this plugin and runs exactly the same code. There is no separate `Addon` branch to synchronize; the old-to-new path and class mapping is in [`docs/PATH_MAP.md`](https://github.com/Jujedie/PlanetGenerator/blob/main/docs/PATH_MAP.md) on GitHub.

## Complete documentation

Read:

**[`docs/COMPLETE_DOCUMENTATION.md`](docs/COMPLETE_DOCUMENTATION.md)**

The complete guide covers installation, all five public classes, all 54 generation parameters, standalone `.planetGeneratorParam` import, exact output paths, export profiles, all 116 resource-related maps, async jobs, runtime getters, tests, migration and limitations.



## What is new in 4.0.0

Physical pipeline (exact ocean ratio, tectonic relief, energy-balance climate, FastScape erosion, resources by geological context), fixed 1 km² cells up to a 12 742 km radius, on-demand planets (`PGPlanetDescriptor`, `PGPlanetCache`, previews, gas-giant tiles), runtime clouds, 16-bit/EXR heightmaps, an optional native library and much faster generation. **A seed no longer gives the same planet as 3.1.0.** See [`docs/CHANGELOG_ADDON.md`](docs/CHANGELOG_ADDON.md).

## Install

Install it from the AssetLib tab, or unzip `planet-generator-addon-<version>.zip` (GitHub release, native library included) at the root of the host project, or copy `addons/planet_generator/`. Then enable **Planet Generator** under **Project -> Project Settings -> Plugins**.

Actual generation requires a local `RenderingDevice`; use Forward+ or Mobile rather than Compatibility/OpenGL.

## Quick example

```gdscript
var spec := PlanetGeneratorService.load_preset(
    "res://presets/test.planetGeneratorParam"
)

# Override a standalone "standard" export if resource maps are required.
spec.export_preset = "complete"

var job := PlanetGeneratorService.generate_planet(spec)
var result := await job.wait_for_result()

if result:
    print(result.get_biome_name_at(Vector2i(100, 100)))
    print(result.get_height_at(Vector2i(100, 100)))
    var iron_map := result.load_layer_image("fer_map")
```

Public classes:

- `PlanetGeneratorService`
- `PlanetGenerationTemplate`
- `PlanetGenerationSpec`
- `PlanetGenerationJob`
- `PlanetGenerationResult`

Everything prefixed `PG...` is internal.
