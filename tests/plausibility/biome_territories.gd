extends Node

## Répartition des biomes (sélection naturelle, 4.3.0) : ce sont le terrain et
## l'eau qui découpent les territoires, pas un bruit.
##
## - à climat égal, les milieux boisés occupent davantage les creux que les
##   crêtes ;
## - une plage borde la mer, jamais l'intérieur d'une plaine basse ;
## - presque aucune cellule n'est seule de son espèce : la concurrence entre
##   voisins élimine les îlots.

const C := preload("res://tests/plausibility/plausibility_common.gd")
const PHASES: Array[String] = [
	"base_elevation", "crust_age", "cratering", "erosion", "final_climate", "water", "ice_caps", "biomes",
]
const WOODED := [
	"Taïga (Forêt Boréale)", "Forêt de montagne", "Forêt Tempérée (Décidue)", "Forêt de Séquoias",
	"Forêt Humide (Rainforest)", "Jungle Tropicale",
]
## Biomes d'eau ou de berge : une cellule seule y est normale (lit de rivière).
const AZONAL := ["Ripisylve", "Plaine Inondable", "Littoral / Plage"]
## Indice d'humidité des lisières forestières (540 à 1 000 mm/an).
const EDGE_HUMIDITY := Vector2(0.35, 0.50)
const MIN_VALLEY_ADVANTAGE := 0.10
const MAX_LONE_CELLS := 0.02
const MAX_BEACH_DISTANCE_CELLS := 3


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	var size := C.DEFAULT_RESOLUTION
	var gpu := PGGPUContext.new(size)
	if gpu == null or gpu.rd == null:
		push_error("[BiomeTerritories] RenderingDevice indisponible")
		get_tree().quit(1)
		return
	var orchestrator := PGGPUOrchestrator.new(gpu, size, C.params(size))
	orchestrator.run_simulation(PHASES)
	var ids := gpu.readback_texture_raw("biome_id").to_int32_array()
	var water := gpu.readback_texture_raw("water_mask")
	var geo := gpu.readback_texture_raw("geo").to_float32_array()
	var climate := gpu.readback_texture_raw("climate").to_float32_array()
	orchestrator.cleanup()
	gpu.cleanup()
	PGGPUContext.shutdown_shared_device()

	var names := PackedStringArray()
	for biome: PGBiome in PGPlanetData.get_biomes_for_gpu(PGPlanetData.TYPE_TERRAN):
		names.append(biome.get_nom())
	var beach_id := names.find("Littoral / Plage")

	var land := 0
	var lone := 0
	var inland_beaches := 0
	var wooded := [0, 0]   # creux, crêtes
	var total := [0, 0]
	for y in range(3, size.y - 3):
		for x in range(size.x):
			var i := y * size.x + x
			if water[i] != 0:
				continue
			land += 1
			var id := ids[i]
			var same := 0
			var mean := 0.0
			for dy in range(-1, 2):
				for dx in range(-1, 2):
					var n := (y + dy) * size.x + posmod(x + dx, size.x)
					if n != i and ids[n] == id:
						same += 1
					mean += geo[(y + 2 * dy) * size.x * 4 + posmod(x + 2 * dx, size.x) * 4]
			if same == 0 and not names[id] in AZONAL:
				lone += 1
			if id == beach_id and not _sea_nearby(water, size, x, y):
				inland_beaches += 1
			var humidity := climate[i * 4 + 1]
			if humidity < EDGE_HUMIDITY.x or humidity > EDGE_HUMIDITY.y:
				continue
			var offset := geo[i * 4] - mean / 9.0
			if absf(offset) < 15.0:
				continue
			var side := 0 if offset < 0.0 else 1
			total[side] += 1
			if names[id] in WOODED:
				wooded[side] += 1

	var valley := float(wooded[0]) / maxf(1.0, total[0])
	var ridge := float(wooded[1]) / maxf(1.0, total[1])
	C.report("biomes.woodland_follows_valleys", valley - ridge >= MIN_VALLEY_ADVANTAGE,
		snappedf(valley - ridge, 0.001), ">= %.2f (part boisée des creux moins celle des crêtes)" % MIN_VALLEY_ADVANTAGE,
		"creux %.3f, crêtes %.3f" % [valley, ridge])
	C.report("biomes.beaches_touch_the_sea", beach_id >= 0 and inland_beaches == 0, inland_beaches,
		"aucune plage à plus de %d cellules de la mer" % MAX_BEACH_DISTANCE_CELLS)
	var lone_share := float(lone) / maxf(1.0, land)
	C.report("biomes.few_lone_cells", lone_share <= MAX_LONE_CELLS, snappedf(lone_share, 0.0001),
		"<= %.2f des terres" % MAX_LONE_CELLS)
	get_tree().quit(0)


func _sea_nearby(water: PackedByteArray, size: Vector2i, x: int, y: int) -> bool:
	for dy in range(-MAX_BEACH_DISTANCE_CELLS, MAX_BEACH_DISTANCE_CELLS + 1):
		for dx in range(-MAX_BEACH_DISTANCE_CELLS, MAX_BEACH_DISTANCE_CELLS + 1):
			if water[clampi(y + dy, 0, size.y - 1) * size.x + posmod(x + dx, size.x)] == 1:
				return true
	return false
