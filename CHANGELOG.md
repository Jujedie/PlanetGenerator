# Changelog

All notable changes to Planet Generator (standalone application and Godot add-on, which share one code base under `addons/planet_generator/`). The add-on keeps a more detailed, lot-by-lot history in [`addons/planet_generator/docs/CHANGELOG_ADDON.md`](addons/planet_generator/docs/CHANGELOG_ADDON.md).

## 4.6.0 — Airless and sterile worlds with a geology of their own

**Airless (Moon, Mercury) and sterile (Mars) planets are no longer those of 4.5.1 for the same seed** (`PGPlanetDescriptor.OUTPUT_REVISION` = 5). Every other planet type is unchanged, byte for byte.

- **Relief shaped by impacts instead of plate tectonics.** Airless worlds get impact basins, basalt seas gathered on the side where the crust is thin, and thousands of craters, from worn to fresh with bright ejecta rays. Sterile worlds get low smooth plains facing old cratered highlands, a volcanic rise, giant basins and canyons.
- **Biomes follow the geology.** Lunar seas, impact craters, deep valleys and polar crater ice used to wait for altitudes that were almost never reached (under 1 % of the land). They now sit where the lava, crater, canyon or shadow is: about 13 % seas and 9–16 % craters on airless worlds, 0.4 % canyons on sterile ones.
- **Polar ice from real shadow.** Ice settles in craters whose floor the Sun never reaches, computed from the obliquity of the planet. It covers about 0.1 % of a Moon-like world, as on the real one.
- **No more fake oceans.** `ocean_ratio` is ignored on these two types; altitude 0 is now their mean surface.

## 4.5.1 — Faster erosion, same planets

Generated planets are unchanged, byte for byte (`PGPlanetDescriptor.OUTPUT_REVISION` stays 4).

- **Faster erosion.** The native erosion now runs on several threads (one per physical core, 8 at most) and only sorts the cells that lie in a depression, instead of all the land at every step. Filling the small hollows afterwards is lighter too. The result does not depend on the number of threads. Measured on an RTX 4060: full simulation 1.43 → 0.91 s at 2048×1024 and 6.1 → 3.4 s at 4096×2048.

## 4.5.0 — Realistic clouds

- **Clouds look like satellite imagery**, both on the generated cloud map and in the runtime simulation. Broken cumulus fields, thick frontal and storm decks and wind-drawn cirrus veils replace the flat, hard-edged patches; edges thin out and cores saturate to white. Detail goes down to the pixel, so a larger map shows more of it.
- **Weather systems.** Mid-latitude lows wind their fronts into commas, in the direction of their hemisphere. The generated map follows the equatorial convergence zone, the clear subtropics and the storm tracks.
- The cloud map of a given seed changes; relief, climate, water, biomes and the final map do not (`PGPlanetDescriptor.OUTPUT_REVISION` stays 4).

## 4.4.0 — Faster generation, same planets

Generated planets are unchanged, byte for byte (`PGPlanetDescriptor.OUTPUT_REVISION` stays 4).

- **Faster generation.** Region growth and cleanup skip the tiles where nothing changes any more, the relief is no longer read back after the erosion phase, erosion sorts its cells faster (about 18 % off that phase), and the administrative integrity check runs in the native library. Measured on a 4-core software GPU: simulation 20.6 → 12.3 s at 2048×1024, 8.8 → 6.1 s at 1500×750, before the erosion gain; generation with every export at 2048×1024: 38.3 → 26.8 s. On a real graphics card the shaders were already a small share of the time, so the gain there comes from the CPU side. Peak video memory drops by 21 %.
- **Add-on: choose the query layers.** `PlanetGenerationSpec.runtime_query_layers` lists the typed-query layers to write; the simulation phases none of them needs are skipped. `PGPlanetCache` uses it.
- **Add-on: light autoload.** The generator is loaded on the first call instead of when the host project starts (1.3 → 0.1 s, 12 MB less in an empty project).
- **Runtime clouds:** large planets are reduced before the simulation starts; peak memory at 2048×1024 goes from 268 to 100 MB. Clouds differ imperceptibly on planets wider than 1024 cells, and are identical below.

## 4.3.0 — Natural selection of biomes

**Biomes are no longer those of 4.2.0 for the same seed** (`PGPlanetDescriptor.OUTPUT_REVISION` = 4). Relief, climate, water and regions are unchanged; the final map only changes through its light biome tint. Biome ids and names are unchanged.

- **The terrain draws the borders, not a noise field.** Each cell gets its own habitat: hollows and valley floors are wetter, ridges and steep slopes drier, slopes facing the equator warmer. Forests now climb up the valley network and grassland stays on the divides. At equal rainfall, woodland covers 47 % of hollows and 26 % of ridges on the reference planet (29 % and 37 % before).
- **Neighbouring biomes compete.** Each biome present around a cell tries to settle there; the one best suited to the habitat wins, and neighbours tip close calls. Cliffs and ridges slow the spread.
- **Riverbanks follow the river.** The riparian strip of constant width is gone: it widens with the flow, stops at the foot of the slopes and blends into the forest in wet climates.
- **Beaches only by the sea.** “Littoral / Plage” no longer covers low plains far inland.
- **Rainforest no longer stops at 30 °C.** That limit drew smooth outlines on hot planets; the rainfall it needs now rises with temperature.
- **Standalone: the five physical climate settings now work.** Obliquity, rotation period, mean-temperature mode, stellar flux and greenhouse factor were never sent to the generator, so their sliders did nothing. **A standalone preset where one of them was moved now gives a different planet**, the one the add-on already gave. With the default values, planets are unchanged. Presets saved earlier hold an obliquity of 23.5° instead of 23.44° (slider rounding): their planet changes very slightly (0.04 °C at most and 0.14 % of biome cells on the reference planet). The obliquity slider now moves in steps of 0.01°.
- **A tiled generation that fails now ends.** Above a radius of about 1630 km, a failure (full disk, read-only folder, missing GPU memory) left the job running forever, blocked the planet cache and kept the standalone buttons disabled. The failure is now reported with its cause.
- **CI:** a failing command piped to `tee` now fails its step, so the performance check can block a regression. Its reference was reset to the counts of 4.2.0: 4.0.1 and 4.2.0 had each added a little GPU work without the check reporting it.

## 4.2.0 — Realistic rain, lakes and rivers

**The same seed no longer gives the same planet as 4.1.0** (`PGPlanetDescriptor.OUTPUT_REVISION` = 3): rain, small hollows, lakes, rivers and the biomes that depend on them change.

- **Rain stays within what Earth records.** Ocean evaporation is capped by the available energy, only 30 % of the water condensed by a mountain range falls on it, and local detail redistributes rain instead of adding some. Wettest land cell on a warm, humid 637 km planet: 72.7 → 15.1 m/yr; Earth-like 500 km: 45.1 → 8.4 m/yr, with a global mean of 927 mm/yr (Earth: about 990).
- **Rivers no longer climb out of hollows.** About 4 to 6 % of river cells used to flow towards a higher cell, by up to 495 m. Hollows too small to hold a lake are now filled at the end of the erosion phase, as are larger basins that receive enough sediment.
- **Lakes follow a water balance.** An arid basin no longer fills up to its spill point: it keeps a smaller closed lake whose evaporation matches the inflow. A full lake passes its flow on to its outlet. Fresh water covers 11.4 → 6.9 % of the land on the 637 km planet, 3.1 → 2.3 % on the Earth-like one.
- **`lake_threshold` is now the minimum depth of a lake.** Shallower hollows are filled. Low values change little, because sediment already fills most shallow basins.
- **“Oasis” means an oasis.** The biome is limited to small water bodies in warm deserts; large lakes in dry climates are now “Lac d'eau douce”.

## 4.1.0 — Generate a single map on demand

- **Only simulate what the requested maps need.** A planet is still simulated whole, but the simulation now stops at the last phase the requested maps depend on: a biome map skips the administrative regions, the resources and the final map. Requested maps are byte-identical to a full generation. Example (Earth-like, 150 km, software GPU, no native library): full generation 14.1 s, biome map 5.7 s, plate map 0.2 s. The gain grows with the planet: the ocean regions alone took 22 s of 50 s at 2048×1024.
- **Add-on:** `PlanetGenerationSpec.only_maps(["biome_colored"])` and the `simulate_all_phases` property; the phases that ran or were skipped are reported in `performance_report["simulation_phases"]`. The simulation stays complete when the runtime query data is requested (default), for gas giants and in the tiled pipeline.
- Generated planets are unchanged (`PGPlanetDescriptor.OUTPUT_REVISION` stays 2).

## 4.0.1 — Shallow-water rendering fix

- **No more light patches in shallow water.** On the final map, the turquoise flat that covered the continental shelf and ended in a hard edge is gone: the sea colour now follows a smoothed depth, with softer, greyer coastal tints. On `topographie_map`, the lightest bathymetric tiers were tightened so they no longer stand out as flat patches (the viewer still decodes altitude from the exact pixel).
- **Softer continental slope.** The start of the slope below the shelf is gentler, so the shelf edge goes through intermediate depths. The share of ocean shallower than 200 m is unchanged (7.0 %). A given seed gives a slightly different sea floor than 4.0.0 (`PGPlanetDescriptor.OUTPUT_REVISION` = 2).

## 4.0.0 — Realistic planets, fixed 1 km² cells, on-demand worlds

This release rebuilds most of the generation pipeline on physical grounds and makes it faster. **The same seed and parameters no longer give the same planet as 3.1.0**: relief, climate, hydrology, resources, region maps and the final map all changed on purpose.  Regenerate existing planets to benefit from the new model. The add-on public API stays at version 2 and is only extended (nothing is removed from `PlanetGeneratorService`, `PlanetGenerationTemplate`, `PlanetGenerationSpec`, `PlanetGenerationJob` or `PlanetGenerationResult`).

### Planetary data (scientific accuracy)

- **Exact ocean ratio.** The requested ocean share (0 to 100 %) is now obtained exactly, through a GPU histogram of the continental noise and a vertical relief shift (before: 30 % requested gave 8.8 %, 90 % gave 100 %).
- **One spherical geometry for every shader.** Lambert cylindrical equal-area grid throughout, with 3D noise on the sphere and a shared `planet_geometry.glslinc`: no more stretched features near the poles or cut at the 0°/360° seam. Mean temperature now matches the requested value (14.3 °C for 15 °C, versus 2.0 °C before).
- **Tectonic relief and realistic sea floors.** Crust type carried by the plates, continental margin (shelf, slope, abyssal plain), orogeny by boundary type and relative speed, median ocean depth around −4.4 km, continuous mountain ranges more than 2000 km long, fractal coastlines, hills and branching ridges.
- **Physical climate.** One-dimensional energy-balance model (North, 1975) with obliquity, rotation period, stellar flux and greenhouse factor (new CLIMATE parameters), three-cell winds, ocean-current anomalies and a stationary moisture transport: 15 °C mean, about 1090 mm/yr of rain, a subtropical dry belt, polar caps that react to obliquity.
- **Frozen seas stay water.** Sea ice, ice shelves and the polar rendering are computed from temperature and the real distance to the coast, in kilometres.
- **Hydrology and erosion.** Native Priority-Flood hydrology (13× faster) and FastScape stream-power erosion (new `erosion` phase; controls for erodibility, duration and hillslope diffusion), with river flow in physical units (precipitation × cell area in km²).
- **Geological resources.** Resource deposits are placed according to 17 geological contexts (subduction arcs, rifts, cratons, sedimentary basins, placers, evaporites, petroleum systems…) and several resources can share a cell.
- **Honest parameters.** Ten sliders that had no effect on the exported maps were removed from the interface and from the schema; old presets that contain them still load (the keys are ignored).

### Rendering

- **Physical final map.** Slope-based multi-directional shading, ambient occlusion, bathymetric shading, wetlands, polar desert, and no more round “arcade” patches: colours come from the 1 km terrain (wetness index, aspect, riparian corridors, jagged ecotones).
- **Rain at full resolution** and wetter continental interiors (Budyko recycling).
- **Prettier secondary maps.** Shaded elevation map with an atlas palette, soft administrative colours with one identifier per unit, new `topographie_map`, improved cartographic and plate maps.
- **Gas giants.** Pixel-art rendering with 14 colour steps, zonal jets whose number follows the Rhines scale, long-lived vortices rotating by hemisphere, palette driven by temperature.
- **Heightmaps.** 16-bit PNG and float32 EXR export of the surface elevation (`complete` and `development` presets).

### Scale and on-demand generation

- **Fixed 1 km² cells up to twice the Earth's radius** (12 742 km). Beyond about 1630 km, a coarse pass then 2048² detail tiles are generated on the GPU and stored on disk, independently of the tile size.
- **Gas giants at 1 km²** up to 140 000 km: a global coarse field plus pure per-tile detail, identical to the byte whatever the request order, seamless across tiles.
- **On-demand planets (add-on).** `PGPlanetDescriptor` (a planet is a seed, parameters and a generator revision, about 1.4 KB), `PGPlanetCache` with priority queue, cancellation, LRU eviction, optional disk cache and a 512×256 preview, plus a 100-planet galaxy demo.
- **Dynamic clouds at runtime** (`PGCloudSimulator`): advection, cyclones, an own reaction-diffusion layer, composed with the final map.

### Speed

- Export of the Standard preset at 2507×1254: 36.0 s → 12.8 s (cartography, topology and plates on the GPU; sampled integrity checks).
- Simulation at 2507×1254 (software Vulkan): removal of a dead erosion loop saved 31 %; native administrative hierarchies 4.6 s → 0.29 s; resources 7.7 s → 0.8 s.
- Persistent pipelines on the shared `RenderingDevice`, cached uniform sets, push constants in 20 shaders, real GPU timestamps per phase. Gains on a physical GPU have not been measured yet.
- **Optional native extension** (C++ GDExtension, Windows, Linux x86_64 and Linux ARM64) for the CPU-heavy steps; the GDScript fallback gives identical results, only slower (the erosion takes 78 s instead of 2.5 s at 2507×1254).

### Interface

- **“Advanced mode” switch**: 36 of the 54 parameters are advanced and hidden by default; hidden parameters keep their default or preset value, so generation is unchanged.

### Project and tooling

- Single code base: the standalone application enables and uses the add-on (`docs/PATH_MAP.md` maps the old paths to the new ones); the 5000-line orchestrator is split into one file per generation phase.
- GitHub Actions: tests on a software Vulkan device (Mesa lavapipe) with plausibility checks against physical invariants, native parity on Linux and Windows, performance reference and release workflow.
- Leveled logger `PGLog`; `tools/run_tests.py`, `tools/perf/`.

## 3.1.0

Dry-world colouring, irregular mineral bodies, export-stage planning and the first public Godot add-on (see `addons/planet_generator/docs/CHANGELOG_ADDON.md`, entries `3.0.0-addon.*` and `3.1.0-addon.1`).

## 3.0.0 and earlier

See the Git history.
