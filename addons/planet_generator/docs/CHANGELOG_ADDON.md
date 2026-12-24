# Planet Generator Addon — Changelog

## 4.6.0

Mondes sans air (type 3) et stériles (type 5) : relief d'impacts au lieu de la tectonique des plaques. `PGPlanetDescriptor.OUTPUT_REVISION` passe à 5 : pour une même graine, ces deux types changent ; les autres restent identiques à l'octet. API publique, identifiants et noms de biomes inchangés.

- `dry_relief.glsl` et `gpu/phases/dry_relief.gd` : bassins d'impact, mers de basalte, volcans, canyons et contraste entre plaines basses et hauts plateaux. Les formes sont tirées sur le CPU en kilomètres, puis posées par le shader avant les cratères.
- `cratering_phase.gd` : jusqu'à 16 000 cratères sur ces mondes, posés du plus vieux au plus jeune. Une liste par bande de 16 lignes évite de parcourir tous les cratères pour chaque case.
- `common/dry_geology.glslinc` : sur ces mondes, `geo.B` porte la province géologique (lave 1, cratère 2, canyon 4, ombre permanente 8) et, en partie décimale, l'éclat des éjectas récents. Les biomes suivent ces provinces et non plus des seuils d'altitude.
- Glace polaire : seulement là où le Soleil n'entre jamais, d'après l'obliquité. Aucune si `ice_probability` vaut 0.
- `ocean_ratio` est ignoré ; l'altitude 0 est la surface moyenne, donc environ la moitié du sol est à une altitude négative.
- `PGPlanetDescriptor.check_version()` tient compte du type : un descripteur de révision 4 reste compatible, sauf pour les types 3 et 5.
- Test : `tests/dry_world_relief`.

## 4.5.1

Érosion native plus rapide. Toutes les sorties sont identiques à l'octet, `PGPlanetDescriptor.OUTPUT_REVISION` reste 4.

- `PGNativeHydrology.erode()` et `erode_geo()` : le calcul passe dans `native/src/fluvial_core.cpp`, réparti sur plusieurs fils (un par cœur physique, 8 au plus, un seul sous 65 536 cases). Seules les cases en dépression passent encore par un Priority-Flood. Le relief ne dépend pas du nombre de fils ; la clé facultative `threads` de la configuration le fixe, pour les tests.
- `condition_relief()` et `find_closed_lakes()` : les petites étendues d'eau et les rivages sont repérés ligne par ligne au lieu d'être parcourus case à case.

## 4.5.0

Nuages réalistes. API publique inchangée.

- `clouds_runtime/cloud_look.glslinc` : aspect commun à `clouds.glsl` (génération) et à `cloud_render.glsl` (simulation). Amas fractals, petits cumulus et cirrus étirés le long du vent, opacité en loi de Beer-Lambert, octaves arrêtées à la taille du pixel.
- `clouds.glsl` : couverture tirée de la circulation générale et de 14 dépressions qui enroulent leurs fronts. Les systèmes ont une taille angulaire fixe.
- `cloud_step.glsl` : les ondes des latitudes moyennes ont une composante zonale tirée de la même fonction de courant, le vent tourne donc autour des dépressions.
- La carte de nuages change pour une même graine. `PGPlanetDescriptor.OUTPUT_REVISION` reste 4 : aucune autre sortie ne change, les planètes sauvegardées restent valides.
- Un rendu plus grand que la simulation (`render_size`) ajoute du détail ; son coût suit le nombre de pixels. À 1024×512, un dessin prend 48 ms sur GPU logiciel, contre 26 ms en 4.4.0.
- `detail_gain` = 0 affiche la seule eau nuageuse simulée ; les valeurs entre 0 et 1 règlent l'irrégularité des contours.

## 4.4.0

Vitesse et mémoire (lot 6 du plan d'optimisation). Toutes les sorties sont identiques à l'octet, `PGPlanetDescriptor.OUTPUT_REVISION` reste 4.

- Croissance et nettoyage des régions terrestres et maritimes : une tuile dont le voisinage n'a pas changé aux passes précédentes est sautée (`active_tiles.glslinc`). `crust_age_jfa.glsl` et `biome_compete.glsl` évitent des calculs répétés. Le relief conditionné par l'érosion sert directement à la phase `water`, sans relecture. `geo_temp` et `flux_temp` n'existent plus ; `crust_age` est libérée après les cratères à toutes les tailles.
- `PlanetGenerationSpec.runtime_query_layers` : couches de requête runtime à écrire (vide = toutes). `PGSimulationPlan` n'exécute que leurs phases, réunies à celles des cartes demandées. `PGPlanetCache` ne simule donc plus les régions ni les ressources.
- `PGNativeAdmin.scan_department_topology()` : parcours des départements du contrôle d'intégrité (5,4 s → 0,1 s à 2048×1024). Une bibliothèque compilée avant cette version reste utilisable, le GDScript prend alors le relais.
- Érosion, creux et hydrologie natifs : les cases sont triées par base (`sort_priority_keys()`), à ordre identique, et la puissance d'aire des crêtes n'est calculée qu'une fois. Phase d'érosion environ 18 % plus courte.
- `PGRuntimeDataWriter` extrait ses canaux par conversion d'image au lieu d'une boucle par cellule ; `write_petroleum_from_rgba8()` est ajoutée. `PGRuntimeDataReader` garde l'entrée de chaque couche ouverte, `PlanetGenerationResult` garde les fiches de biomes déjà traduites et ne décode plus `river_map.png` quand la couche `river_biome_id` existe.
- L'autoload `PlanetGeneratorServiceRuntime` ne charge le générateur (`planet_generator_service_impl.gd`) qu'au premier appel. Ses méthodes et signaux sont inchangés, mais leurs types déclarés sont génériques (`RefCounted`, `Resource`, `Node`).
- `PGCloudSimulator.setup_from_result()` réduit les champs à 1024×512 (ou à `sim_size` s'il est plus grand) avant leur conversion en RGBA32F.
- Godot 4.7 peut planter à la fermeture du tout premier `--import` d'un projet qui découvre une extension native, même sans aucun script. L'import est alors complet, le suivant se termine normalement.

## 4.3.0

Répartition des biomes par sélection naturelle. `PGPlanetDescriptor.OUTPUT_REVISION` passe à 4 : pour une même graine, les biomes changent ; relief, climat, eau et régions sont ceux de la 4.2.0. Identifiants et noms de biomes inchangés, API publique inchangée.

- `biome_classify.glsl` calcule l'habitat de chaque cellule (texture temporaire `biome_habitat`, RGBA16F) : position dans le relief à quatre échelles (1,5 à 24 km), eau des vallées d'après le débit d'amont, drainage des pentes, exposition. Les bruits climatiques à l'échelle du globe et les « territoires » aléatoires sont supprimés ; reste une faible variation des sols, fractale jusqu'à la cellule.
- `biome_compete.glsl` (remplace `biome_smooth.glsl`) : quatre générations de concurrence entre biomes voisins, aptitude à l'habitat + soutien du voisinage, dispersion freinée par le dénivelé. Réglages : `NEIGHBOR_WEIGHT`, `DISPERSAL_KM`, `BARRIER_M`.
- `biome_niche.glslinc` : table des biomes, contraintes de Köppen et aptitude, communes aux deux passes.
- Ripisylve et Plaine Inondable : largeur selon le débit et le dénivelé au-dessus du lit ; la ripisylve s'efface en climat forestier humide.
- `CLIMATE_FLAG_COASTAL` (« Littoral / Plage » : mer à moins de 1,3 km environ, une cellule au minimum) et `CLIMATE_FLAG_HUMID` (« Forêt Humide » : pluie ≥ 1,7 fois le seuil d'aridité ; sa température maximale passe de 30 à 36 °C).
- Limite : le pipeline tuilé hérite des biomes de la simulation grossière.
- Tests : `tests/plausibility/biome_territories`.
- `PGPlanetGeneratorBackend` : une génération tuilée qui échoue émet `generation_cancelled(reason)`, comme le chemin monolithique. Le job passe en `FAILED` avec la cause dans `error["code"]`, et `PGPlanetCache` traite les planètes suivantes. Test : `tests/tiled_failure_test`.
- `PGParameterSchema` : pas de `obliquity_deg` ramené de 0,5 à 0,01, pour que le curseur puisse prendre la valeur par défaut de 23,44°. Planètes de l'add-on inchangées, `PGPlanetDescriptor.OUTPUT_REVISION` reste 4.

## 4.2.0

Pluies, creux, lacs et rivières. `PGPlanetDescriptor.OUTPUT_REVISION` passe à 3 : une même graine ne redonne pas la planète de la 4.1.0. API publique inchangée.

- `climate_moisture.glsl` : évaporation océanique plafonnée par l'énergie disponible, efficacité orographique de 30 %, évapotranspiration bornée par l'aridité, subsidence subtropicale plus sèche, échanges turbulents bornés par la saturation. `precipitation.glsl` : le détail local redistribue la pluie de la maille grossière (écart logarithmique borné à 0,9).
- `PGDrainageBasins` (nouveau, `runtime/gpu/drainage_basins.gd`, jumeau natif `native/src/drainage.cpp`) : décomposition en bassins emboîtés. `condition_relief()` comble les petits creux et les bassins ensablés à la fin de la phase `erosion` ; `find_closed_lakes()` fait le bilan d'eau des lacs dans la phase `water` (types Terran et Mort).
- `PGHydrologySolver.solve_surface_and_water()` : argument facultatif `closed_lakes` ; un lac couvre tout son lit jusqu'au seuil et, plein, transmet son débit à son exutoire. `lake_limits()` donne la profondeur et la taille minimales d'un lac.
- Seuils des rivières : au plus le débit moyen d'un bassin de 250 km² (rivière × 4, fleuve × 16), pour qu'un seul grand fleuve n'efface pas les autres.
- Biome « Oasis » réservé aux petits points d'eau des déserts chauds (`CLIMATE_FLAG_OASIS`).
- Limites : un lac sans exutoire reste typé eau douce (2) dans `water_type`, l'eau salée (1) désignant la mer. Le pipeline tuilé garde son propre routage macro.
- Bibliothèque native à recompiler : une ancienne version est ignorée et le repli GDScript, identique mais plus lent, prend le relais.
- `PGPlanetCache` : un chargement pouvait rester bloqué, le dictionnaire de travail étant modifié pendant sa lecture par le thread de chargement.
- Tests : `tests/plausibility/water_cycle`, parité native étendue aux bassins.

## 4.1.0

Génération d'une seule carte à la demande. La planète est toujours simulée en entier, mais seulement jusqu'aux phases dont les cartes demandées dépendent : `PGSimulationPlan.phases_for(params)` déduit les phases de l'étape d'export (`PGPlanetExporter.stage_plan_for()`), `PGGPUOrchestrator.run_simulation(only_phases)` saute les autres. Une carte demandée seule est identique octet pour octet à celle d'une génération complète (`tests/simulation_plan_gpu_test`, Earth-like et Mars-like). La simulation reste complète si `export_runtime_query_data` est vrai (défaut), si `simulate_all_phases` est vrai, pour les géantes gazeuses et en génération tuilée.

- API : `PlanetGenerationSpec.only_maps(keys)` (preset `custom` + désactivation des couches runtime, de l'intégrité, de la carte cartographique et de la grille) et propriété `simulate_all_phases`. Les phases exécutées et sautées sont dans `performance_report["simulation_phases"]`.
- `PGPlanetIntegrityChecker` : la couverture maritime n'est plus un échec quand les régions océaniques n'ont pas été simulées (`simulated_phases` dans les paramètres).
- Mesures (Earth-like 150 km, lavapipe 4 cœurs, sans bibliothèque native) : complète 14,1 s ; plaques 0,2 s ; relief 5,6 s ; climat 5,5 s ; biomes 5,7 s ; carte finale 6,9 s ; administration 7,6 s.
- Sorties inchangées : `PGPlanetDescriptor.OUTPUT_REVISION` reste 2.

## 4.0.1

Correctif de rendu des eaux peu profondes. `PGPlanetDescriptor.OUTPUT_REVISION` passe à 2 : le début du talus sous le plateau continental est plus doux (`base_elevation.glsl`, exposant 0,8 → 1,25 ; part de l'océan à moins de 200 m inchangée). `final_map.glsl` : teinte de la mer calculée sur une profondeur lissée (`smoothedSeaDepth`), turquoise limité au liseré côtier, rampes de profondeur qui se recouvrent. `COULEURS_ELEVATIONS` : paliers bathymétriques de −1 à −800 m resserrés. Résumé : [`../../../CHANGELOG.md`](../../../CHANGELOG.md).

## 4.0.0

Premier numéro commun au standalone et à l'add-on (plus de suffixe `-addon.N`). API publique version 2, étendue sans rien retirer. Le détail des lots ci-dessous remplace les anciennes entrées « Non publié ». Résumé pour les utilisateurs : [`../../../CHANGELOG.md`](../../../CHANGELOG.md).

**Sorties modifiées** : une même graine ne redonne pas la planète de la 3.1.0 (`PGPlanetDescriptor.OUTPUT_REVISION` = 1 à partir de cette version). Les clés de paramètres retirées au lot L3 (`erosion_iterations`, `erosion_rate`, `rain_rate`, `evap_rate`, `flow_rate`, `deposition_rate`, `capacity_multiplier`, `flux_iterations`, `base_flux`, `propagation_rate`) sont ignorées sans erreur dans les anciens templates et presets.

### Lots sans entrée détaillée plus bas

- **V0.1 / V0.2** : code unique sous `addons/planet_generator/` (voir `docs/PATH_MAP.md`), orchestrateur découpé en une phase par fichier (`runtime/gpu/phases/`), CI sur Vulkan logiciel (Mesa lavapipe), `tools/run_tests.py` et tests de plausibilité (`tests/plausibility/`, `known_failures.json`).
- **L1** : ratio océan exact (histogramme GPU du bruit continental, puis décalage vertical du relief `ocean_level_adjust.glsl`), de 0 à 100 %.
- **L2** : mer et lac gelés restent de l'eau ; banquise en km, biomes `Banquise`, `Banquise Acide` et `Banquise Grise` ajoutés en fin de `PGPlanetData.BIOMES` (identifiants existants inchangés).
- **L3** : boucle d'érosion morte supprimée (simulation −31 %) et dix curseurs sans effet retirés du schéma.
- **L4** : export rapide : cartographie, topologie et plaques sur GPU, intégrité `sampled` en Minimal et Standard (`integrity_mode` pour forcer), export Standard à 2507×1254 de 36 s à 12,8 s.
- **L6** : géométrie sphérique unique (`shaders/common/planet_geometry.glslinc`, `PGPlanetGridContract.cell_size_km()` et `cell_distance_km()`), bruit 3D sur la sphère, moyenne de température respectée.
- **L7** : extension native C++ facultative (`native/`, `PGNative.admin()`), `PG_DISABLE_NATIVE=1` force le repli GDScript, parité à l'octet vérifiée.
- **L9** : relief tectonique (croûte portée par les plaques, marge continentale, orogenèse selon le type de frontière) et fonds marins réalistes.
- **L10** : climat physique (`PGClimateModel`, bilan d'énergie 1D, vents, humidité) ; paramètres `obliquity_deg`, `rotation_period_hours`, `stellar_flux`, `greenhouse_factor`, `physical_mean_temperature` (catégorie CLIMAT).
- **L11** : hydrologie native (`PGNative.hydrology()`) et érosion FastScape (phase `erosion` ; `fluvial_erodibility`, `erosion_duration`, `hillslope_diffusion`), flux en grandeurs physiques.
- **L12** : ressources selon 17 contextes géologiques, plusieurs ressources par cellule, couches runtime `resources` et `petroleum`, getters `get_resources_at()`, `has_resource_at()`, `get_main_resource_at()`, `get_petroleum_at()`.
- **Rendu** (PR 74 à 78) : fin de l'effet « arcade » de la carte finale, pluie à pleine résolution, cartes d'élévation, administratives, cartographique et plaques embellies (nouvelle `topographie_map`), géantes gazeuses en pixel art à 14 paliers, côtes fractales, collines et crêtes ramifiées.
- **L17** : nuages dynamiques au runtime (`PGCloudSimulator`, cyclones, composition avec `PGSurfaceCompositor`).

### Lot L14 (balayage des dispatchs et référence de performance)
- Les phases de simulation n'allouent plus de buffer ni d'uniform set par dispatch : les paramètres de 20 shaders (`base_elevation`, `crust_age_*`, `cratering`, `water_fill`, `river_*`, `biome_*`, `ice_caps`, `clouds`, `region_*` et `ocean_region_*` de placement et de finalisation, `final_map`, `tiled_detail_*`) passent de blocs uniformes (UBO) à des push constants, avec le même contenu octet pour octet.
- `PGGPUContext` : `get_cached_set()`, `get_image_set()` et `get_storage_set()` conservent les uniform sets pour la durée du contexte et les recréent si une texture ou un buffer lié a changé de RID. Les passes JFA de l'âge de croûte et la classification suivie du lissage des biomes tiennent chacune dans une seule compute list (barrières explicites). Le runner tuilé ne crée plus d'UBO ni de set par tuile.
- Aucun changement de sortie : les 278 textures de 7 types de planète × 2 graines (256×128) et la génération tuilée (hauteur, flux, carte finale à 250 km) sont identiques à l'octet avant et après. Mesures sous lavapipe (4 cœurs, extension native) : 752×376 6,1 → 5,4 s, 2048×1024 52,0 → 49,8 s, 4096×2048 202 → 193 s, 47 → 35 compute lists. Le GPU logiciel exécute les shaders sur le CPU : le gain porte sur le coût d'enfilement par dispatch, plus sensible sur un GPU réel.
- `tools/perf/perf_bench.gd` (banc de bout en bout, temps GPU par phase), `tools/perf/check_perf.py` (comparaison à `tools/perf/perf_baseline.json`, mesures structurelles strictes et temps avec tolérance), `tools/perf/layer_hashes.gd` (parité des couches) et workflow `.github/workflows/perf.yml` (résumé de job et artefact `perf-report`). Test garde-fou `tests/gpu_dispatch_hygiene`.
- Hors périmètre : phase `gas_giant` (lot L16) et exports (`exporter.gd`, `cartographic_renderer.gd`), qui dispatchent encore sans l'API commune.

### Lot L16 (géantes gazeuses à 1 km² par tuiles)
- Une géante gazeuse réelle (Jupiter : 69 911 km, 350 482 × 175 241 cellules de 1 km²) n'est jamais allouée en entier. `PGGasGiantAtmosphere` (`runtime/gpu/gas_giant_atmosphere.gd`) calcule un champ atmosphérique global grossier déterministe (pipeline gazeux existant sur 2048×1024, échelle de Rhines ramenée au rayon réel : environ 12 bandes par hémisphère pour Jupiter), puis un shader de tuile (`gas_giant_tile.glsl`) rend chaque cellule de 1 km² comme fonction pure de sa position globale, de la graine et du colorant grossier. Le résultat est identique à l'octet quels que soient l'ordre des requêtes et la taille des tuiles, sans couture entre tuiles ni à la longitude 180° ni aux pôles.
- Le rendu pixel art à 14 paliers (PR 76) est conservé : le corps de `gas_giant_final.glsl` est extrait dans `shaders/common/gas_giant_surface.glslinc` (sortie historique identique à l'octet, vérifiée par hash sur trois graines). À petite échelle de cellule, une cascade de rouleaux de cisaillement et un bruit gauchi ajoutent du détail jusqu'à la cellule (`gas_giant_detail_gain`, 4,0 par défaut, 0 = rendu historique).
- Cache L18 : `PGPlanetCache.request_gas_giant_tiles(descriptor, tiles, priority, options)` (et `PlanetGeneratorServiceRuntime.request_gas_giant_tiles`, capacité `gas_giant_tiles`) ; `get_gas_giant()` renvoie un `PGGasGiantField` (`get_tile()`, `sample()`, `get_overview()`). File de priorité, annulation, éviction LRU de tuiles (96 Mo par géante) et budget global `gas_giant_budget_bytes` (256 Mo), `pin_gas_giant`/`unpin_gas_giant`. L'aperçu 512×256 d'une géante vient du champ grossier ; `request_planet` sur une géante atmosphérique est refusé (`use_gas_giant_tiles`), `request_gas_giant_tiles` sur une rocheuse aussi (`not_atmospheric`).
- Rayon des géantes gazeuses jusqu'à 140 000 km (`gas_giant_max` dans le schéma ; les rocheuses restent à 12 742 km). `PGPlanetDescriptor.get_grid_dimensions()` suit le type de planète, `uses_atmospheric_tiles()` indique le chemin tuilé (rayon > ~1630 km). Le job de génération classique d'une telle géante produit la carte globale à la résolution grossière.
- Paramètres optionnels : `gas_giant_coarse_width` (256 à 4096), `gas_giant_tile_size` (64 à 4096, 1024 par défaut), `gas_giant_detail_gain`, `gas_giant_rhines_radius_km`.
- Mesures sous lavapipe (4 cœurs) : champ grossier 2048×1024 environ 2,9 s (une fois par planète, 40 Mo) ; tuile 1024² (1 048 576 km²) environ 0,46 s.
- Échelle de Rhines continue : jusqu'à ~1630 km elle reste celle des maquettes (rayon de la planète) ; de là à Jupiter le rayon de Rhines est interpolé en logarithme vers la référence de Jupiter (150 km, 12 bandes), puis proportionnel au rayon (`PGGasGiantAtmosphere.rhines_radius_for`). Plus de saut de bandes à la frontière.

### Lot L18 (génération de planètes à la demande)
- `PGPlanetDescriptor` (`public/planet_descriptor.gd`) : une planète = graine + paramètres + version du générateur, environ 1,4 Ko en JSON (100 descripteurs : 140 Ko). Identifiant stable `get_id()` (indépendant du nom de la planète et de la version de l'add-on). `check_version()` compare la révision des sorties (`PGPlanetDescriptor.OUTPUT_REVISION`, à incrémenter dès qu'un lot change ce que produit une même graine) : un descripteur qui ne redonnerait plus la même planète est signalé.
- `PGPlanetCache` (`runtime/service/planet_cache.gd`), accessible par `PlanetGeneratorService.get_runtime().request_planet(descriptor, layers, priority, options)` : génération asynchrone avec file de priorité (un seul calcul GPU à la fois, `request.set_priority()` quand le joueur s'approche), fusion des demandes sur le même descripteur, annulation (retrait de la file ou interruption de la génération avec libération des ressources GPU), éviction LRU des planètes complètes sous un budget mémoire réglable (`memory_budget_bytes`, 256 Mo par défaut), épinglage, cache disque optionnel avec budget et éviction LRU, signaux `planet_ready`, `preview_ready`, `planet_evicted`, `version_mismatch`.
- Couches de jeu choisies par l'appelant (`color`, `altitude`, `water`, `biomes`, `temperature`, `precipitation` ; par défaut les quatre premières) : seules les cartes et couches de données nécessaires sont exportées puis chargées en mémoire. Un même descripteur redonne les mêmes octets quelles que soient l'ordre des requêtes, les couches demandées avec lui et l'état du cache (mémoire, disque, régénération).
- Aperçu 512×256 (`request_planet_preview`, `PGPlanetPreview`) : couleur finale, altitude, masque d'eau, environ 0,4 Mo compressés (100 aperçus : moins de 60 Mo), conservé pour toutes les planètes connues. Il vient d'une passe grossière du générateur (grille d'environ 512 cellules de large, comme la passe grossière du pipeline tuilé), donc il est environ 8 fois plus rapide que la planète complète à 300 km et identique à l'octet que la planète ait été générée ou non.
- Rayons au-delà de l'enveloppe monolithique (~1630 km) : le cache délègue au pipeline tuilé, garde le jeu de tuiles sur disque et ne charge que les tuiles demandées (`options.tiles`, `PGPlanetCacheEntry.get_tile()`).
- `PlanetGeneratorServiceRuntime.generate_planet()` accepte un dernier paramètre optionnel `param_overrides` ; capabilities `on_demand_planets` et `planet_descriptors`.
- Démo `examples/galaxy/` (cent planètes, aperçus en arrière-plan, planète complète à l'approche) et banc `ondemand_benchmark.tscn`.
- Mesures sous lavapipe (GPU logiciel, 4 cœurs), planète complète aux quatre couches par défaut puis aperçu : 150 km 8,5 s ; 300 km 30 s (aperçu 4,0 s) ; 500 km 80 s (aperçu 3,9 s) ; 1000 km 356 s (aperçu 4,1 s, planète en mémoire 126 Mo).

### Lot L13 (rendu de la carte finale et géantes gazeuses)
- `final_map` : relief ombré en pentes physiques (m/m, taille réelle des cellules et rayon réel, plus aucun pas relatif à la largeur de l'image), ombrage multidirectionnel à quatre azimuts pondérés, occlusion ambiante légère, ombrage bathymétrique qui s'efface avec la profondeur.
- Petites cuvettes inondées (moins d'environ 40 km², audit V3) rendues en zones humides ; lacs d'eau douce plus sombres que les hauts-fonds côtiers. La donnée `water_mask` est inchangée.
- Terres polaires froides et sèches en gravier gris (désert polaire) au lieu d'un sable beige ; calotte de glace terrestre dès -6/-15 °C.
- Nouveau contrat d'éclairage partagé `runtime/shaders/common/surface_lighting.glslinc` (soleil nord-ouest 45°, ombre portée des nuages, composition) et `PGSurfaceCompositor` (`final_composite_clouds.glsl`) : compose `final_map` avec une couche de nuages RGBA8 en alpha droit et leurs ombres. Prévu pour les nuages au runtime (lot L17).
- Géantes gazeuses : jets zonaux symétriques dont le nombre suit l'échelle de Rhines (rotation `rotation_period_hours`, rayon), vortex durables (grand anticyclone, ovales blancs) tournant selon l'hémisphère, régime polaire distinct, palette pilotée par `avg_temperature`.

### Lot L13 (export de la hauteur)
- Presets `complete`/`development` (or `custom` keys `heightmap_16`, `heightmap_exr`) export the surface elevation as `heightmaps/heightmap_16.png` (16-bit greyscale, quantized with `heightmaps/heightmap_16.json`, ≤ 0.5 m error) and `heightmaps/heightmap.exr` (float32 metres). Never for gas giants.
- `PlanetGenerationResult.has_heightmap()`, `get_heightmap_paths()`, `get_heightmap_metadata()`, `load_heightmap_image()`; capability `heightmap_export`.
- New `PGHeightmapCodec` (16-bit PNG encoder/decoder; Godot's `Image` only handles 8-bit PNG).

### Lot L8 (grands rayons à cellule fixe de 1 km²)
- Planet radius now goes up to 12 742 km (twice the Earth). A cell always covers 1 km², so the grid follows the radius (Earth: 31 939 × 15 970 cells).
- Beyond the monolithic envelope (~1630 km), generation is tiled: the unchanged monolithic pipeline runs on a grid k times coarser (Mars k=3, Earth k=6), then 2048² tiles of 1 km² cells are derived on the GPU (`tiled_detail_*.glsl`) and stored on disk. Ocean ratio exact via a global height histogram, sink-free D8 drainage that follows the coarse drainage tree, results independent of the tile size.
- `force_tiled_generation` routes a planet that fits the monolithic envelope through the tiled path (comparisons, tests). The experimental tiled simulator (5 simplified shaders, `PGGlobalHydrologyContext`, `PGGlobalDrainageRouter`) is removed.
- Manifests publish surface gravity, escape velocity and mass (`PGPlanetPhysics`).

### Lot L5 (infrastructure GPU)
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
