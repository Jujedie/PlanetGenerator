# Tests de plausibilité

Ces scènes vérifient que les planètes générées respectent des invariants physiques et que chaque paramètre exposé a un effet réel. Elles ne comparent jamais à des empreintes figées : un lot qui modifie volontairement les sorties n'a rien à régénérer.

## Lancer

```bash
python3 tools/run_tests.py tools/ci/godot_xvfb.sh                  # suite complète
python3 tools/run_tests.py tools/ci/godot_xvfb.sh --filter plausibility
```

Sous Linux sans GPU, `tools/ci/godot_xvfb.sh` lance Godot sous Xvfb avec le pilote Vulkan logiciel de Mesa (`apt-get install mesa-vulkan-drivers xvfb`). `GODOT_BIN` désigne l'exécutable Godot. Sous Windows ou avec un vrai GPU, passer directement le chemin de Godot.

## Protocole

Chaque scène imprime une ligne `PLAUSIBILITY_CHECK {json}` par contrôle (`id`, `ok`, `measured`, `expected`, `detail`) et quitte avec le code 0 dès que la mesure a pu être faite, même si des contrôles échouent. Le code 1 signale une mesure impossible (pas de `RenderingDevice`, orchestrateur non initialisé).

`tools/run_tests.py` confronte ensuite les contrôles à `known_failures.json` :

| Contrôle | Listé dans `known_failures.json` | Résultat CI |
|---|---|---|
| réussi | non | vert |
| échoué | oui | vert (échec connu) |
| échoué | non | rouge (régression) |
| réussi | oui | rouge : retirer l'entrée dans la même PR |

Le lot qui corrige un défaut retire donc lui-même son entrée.

## Scènes

| Scène | Contrôles | Défauts de l'audit |
|---|---|---|
| `ocean_ratio` | océan obtenu à ±1 point du demandé de 0 à 100 % ; fonds marins conservés (médiane <= -3000 m, moins de 10 % de l'océan à moins de 200 m) | A1, R2 |
| `polar_ocean` | au plus 1 % des cellules sous le niveau de la mer classées terre | A3 |
| `temperature_latitude` | décroissance équateur → pôles en latitude réelle, moyenne globale = `avg_temperature` ± 2 °C, profil zonal terrestre | A2, R3 |
| `hypsometry` | terres au-dessus de 3000 m sur Mountain World ; planète terrestre : 1 à 5 % des terres au-dessus de 3000 m, océan médian entre -4500 et -3500 m, moins de 10 % de l'océan à moins de 200 m ; chaîne continue de plus de 1000 km à 1000 km de rayon | R2 |
| `cell_geometry` | `planet_geometry.glslinc` identique à `PGPlanetGridContract`, aire de chaque cellule = 1 km² à 0,1 %, relief isotrope à 10° et 60° de latitude, couture 0°/360° invisible | A2 |
| `climate_physics` | Earth-like : équateur 24-30 °C, pôles -30 à -18 °C, pluie moyenne 700-1200 mm/an, bande de terres la plus sèche à 15-35°, glace plus étendue à faible obliquité, mode physique sensible au flux stellaire | L10 |
| `water_cycle` | pluie la plus forte sur les terres entre 1 et 13 m/an ; aucune cellule terrestre dont l'aval est plus haut ; eau douce sur 5 % des terres au plus ; oasis petites et en climat désertique (planètes terrestre et aride) | H19 |
| `biome_territories` | à climat égal, les creux sont plus boisés que les crêtes (écart ≥ 0,10) ; aucune plage loin de la mer ; au plus 2 % de cellules seules de leur espèce | 4.3.0 |
| `parameter_sensitivity` | déterminisme sur deux exécutions ; chaque curseur du schéma modifie au moins une couche exportée | A4, Q5 |

Toutes les mesures se font à 752×376 : rayon 150 km et cellules fixes de 100 ha (1 km²). La grille est équivalente (contrat de Lambert) : une part de cellules est une part de surface, et la latitude réelle d'une ligne vient de `PlanetGridContract.global_cell_to_world()`.
