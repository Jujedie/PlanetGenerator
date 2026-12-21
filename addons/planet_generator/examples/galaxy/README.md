# Démo galaxie (lot L18)

Cent planètes décrites par un `PGPlanetDescriptor` (graine et paramètres, environ
1,4 Ko chacune), aucune stockée. La scène `galaxy_demo.tscn` :

- demande l'aperçu 512×256 de chaque planète en arrière-plan, les plus proches
  du curseur d'abord (`request.set_priority()` à chaque image) ;
- génère la planète complète quand on maintient le curseur dessus, et annule la
  demande précédente devenue inutile ;
- borne la mémoire avec le budget du cache (`memory_budget_bytes`) ; un clic
  épingle la planète affichée (`cache.pin()`) ;
- `S` sauvegarde les cent descripteurs (`user://galaxy_demo_save.json`) ; au
  rechargement, un descripteur issu d'un générateur aux sorties différentes est
  signalé (`version_mismatch`).

Le bandeau du haut affiche la mémoire, la file et la pire image de la dernière
seconde : le calcul GPU tourne sur un fil dédié, l'interface reste fluide.

`ondemand_benchmark.tscn` mesure le temps de génération à la demande (variable
d'environnement `PG_BENCH_RADII`, par défaut `300,500,1000`).

Usage minimal dans un jeu :

```gdscript
var descriptor := PGPlanetDescriptor.create("Earth-like", 424242, {"planet_radius": 500.0})
var cache := PlanetGeneratorService.get_runtime().get_planet_cache()
cache.memory_budget_bytes = 256 * 1024 * 1024
var request := cache.request_planet(descriptor, ["color", "altitude", "water", "biomes"], 10.0)
var planet: PGPlanetCacheEntry = await request.wait_for_result()
var color: Image = planet.get_layer_image("color")
```
