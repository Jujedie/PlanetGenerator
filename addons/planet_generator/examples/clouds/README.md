# Nuages dynamiques au runtime (lot L17)

`PGCloudSimulator` (`addons/planet_generator/public/cloud_simulator.gd`) fait vivre les nuages d'une planète déjà générée : ils suivent les vents de L10, se forment et se dissipent selon l'humidité et l'ascendance, et des cyclones tropicaux naissent, migrent et meurent. La démo `cloud_demo.tscn` montre le tout sur la carte finale, ombres portées comprises.

## Utilisation minimale

```gdscript
var sim := PGCloudSimulator.new()
sim.cyclone_born.connect(func(info): print("cyclone ", info["id"], " en ", info["lat_deg"], ", ", info["lon_deg"]))
sim.cyclone_ended.connect(func(info): print("fin après ", info["age_days"], " j"))
sim.setup_from_result(result, {"time_scale": 3600.0})  # PlanetGenerationResult généré avec export_runtime_query_data = true
sim.set_surface(result.load_layer_image("final_map"))   # optionnel : pour obtenir l'image composée
sim.start()

func _process(delta):
    sim.step(delta)                                   # avance selon time_scale (secondes simulées par seconde réelle)
    texture.update(sim.get_composited_image())        # surface + nuages + ombres
```

Autres points d'entrée : `setup_from_layers(layers, dims, params, options)` (octets bruts des couches `climate`, `climate_physics`, `water_mask`, `clouds`) et `setup_from_gpu(gpu, params, options)` (juste après une génération, sur le même thread).

## API

Contrôle du temps : `start()`, `pause()`, `resume()`, `is_running()`, `set_time_scale()`, `step(delta)`, `advance_substeps(n)`, `advance_days(d)`, `get_simulation_time_days()`.

Lecture : `get_cloud_cover_at(lat_deg, lon_deg)` (0 à 1), `get_mean_cloud_cover()`, `get_cloud_image()` (RGBA8, alpha droit), `get_cloud_texture()` (ImageTexture), `get_cloud_texture_rid()` (RID du RenderingDevice propre au simulateur), `get_composited_image()`.

Cyclones : signaux `cyclone_born(info)` et `cyclone_ended(info)`, `get_cyclones()`, `spawn_cyclone(lat, lon, intensité)`. Les cyclones tournent dans le sens inverse des aiguilles d'une montre au nord, dans le sens horaire au sud.

Options utiles (dictionnaire passé au `setup_*`) : `sim_size` (1024×512 par défaut), `render_size` (0 = taille de simulation), `time_scale`, `seed`, `cloud_coverage`, `cloud_density`, `atmosphere_type`, `wind_multiplier`, `front_strength`, `turbulence`, `cyclones_enabled`, `cyclones_per_year` (14), `cyclone_strength`, `start_time_days` (saison de départ), `spin_up_days` (mise en régime initiale, 1 jour par défaut si la planète a déjà des nuages).

## Choix techniques à connaître

La simulation est déterministe : même graine, mêmes couches et même nombre de sous-pas donnent le même état, quel que soit le découpage en appels de `step()` (pas fixe de 900 s simulées, au plus 4 sous-pas par appel pour borner le coût d'une image).

Les nuages sont advectés par rétro-trajectoire sur la sphère (arcs de grand cercle), sans singularité aux pôles et avec un raccord exact à 0°/360°. Les longueurs sont ramenées à un rayon de référence de 6371 km (même similitude que le climat L10) : une planète de 150 km a des systèmes nuageux de même taille angulaire qu'une planète de 6371 km. Un champ d'étiquettes lagrangien porte le détail fin, de sorte que les formes restent nettes (seuil franc, pas de flou) pendant qu'elles se déplacent.

Le simulateur crée son propre `RenderingDevice` local. Le contexte partagé de `PGGPUContext` appartient au thread de génération, et un `RenderingDevice` local ne peut pas servir depuis un autre thread : l'utiliser depuis la boucle de jeu produit des erreurs « render thread » et des blocages. Pour récupérer les nuages dans votre propre rendu, passez par `get_cloud_image()` ou `get_composited_image()`.

## Limites

Pour une planète en génération tuilée (grand rayon), la simulation tourne sur la grille exportée, pas sur les tuiles de 1 km². Le coût d'un pas est d'environ 46 ms en 1024×512 sous lavapipe (processeur) ; la cible de moins de 2 ms ne se mesure que sur un vrai GPU.

## Démo

`cloud_demo.tscn` génère une petite planète Earth-like (une vingtaine de secondes) ou ouvre un projet existant via la variable d'environnement `PG_CLOUD_DEMO_PROJECT`. Touches : Espace = pause, + et − = vitesse du temps, C = faire naître un cyclone, R = nouvelle planète. `PG_CLOUD_DEMO_SHOT=fichier.png` et `PG_CLOUD_DEMO_SECONDS=n` écrivent une capture puis quittent.

## Tests

`tests/cloud_runtime_dynamics` (sens des vents par bande de latitude, raccord à 180°, pôles, déterminisme), `tests/cloud_runtime_cyclones` (sens de rotation par hémisphère, signaux), `tests/cloud_runtime_planet` (planète complète : couverture stable à ±5 % sur 1000 pas, raccord, un an de cyclones, coût d'un pas).
