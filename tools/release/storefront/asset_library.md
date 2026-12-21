# Godot Asset Library — champs du formulaire

| Champ | Valeur |
| --- | --- |
| Asset name | Planet Generator |
| Category | Tools |
| Godot version | 4.7 |
| Version string | 4.0.0 |
| Repository host | Custom |
| Download URL | https://github.com/Jujedie/PlanetGenerator/releases/download/v4.0.0/planet-generator-addon-4.0.0.zip |
| Issues URL | https://github.com/Jujedie/PlanetGenerator/issues |
| Repository URL | https://github.com/Jujedie/PlanetGenerator |
| Icon URL | https://raw.githubusercontent.com/Jujedie/PlanetGenerator/main/data/img/icon.png |
| License | MIT |

## Description

GPU procedural planet generation for Godot 4.7. Generates rocky planets and gas giants from a seed on a fixed 1 km² cell grid (up to twice the Earth's radius): tectonic relief, energy-balance climate, rivers and FastScape erosion, biomes, administrative regions, geological resources and a physically shaded final map.

Built for games: typed per-cell queries (height, temperature, rain, biome, water, region, resources) without going through PNG files, asynchronous jobs with progress and cancellation, an on-demand planet cache with a priority queue, LRU eviction and 512×256 previews (a galaxy of a hundred planets is a 1.4 KB descriptor each), dynamic clouds, and 1 km² gas-giant tiles.

Requires the Forward+ or Mobile renderer (a Vulkan GPU with compute shaders). The archive includes an optional native library (Windows, Linux x86_64 and Linux ARM64) that speeds up the CPU steps with identical results.

Documentation: addons/planet_generator/docs/COMPLETE_DOCUMENTATION.md. The standalone application (parameter editor, map viewer, batch export) is available on GitHub and itch.io.

## Installation

Install from the AssetLib tab, then enable **Planet Generator** in Project > Project Settings > Plugins.
