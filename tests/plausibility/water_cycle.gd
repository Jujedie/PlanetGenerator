extends Node

## Pluies, lacs et rivières : ordres de grandeur terrestres et cohérence du
## réseau hydrographique avec le relief exporté.
##
##   - pluie : aucun point au-delà de ce que reçoivent les stations les plus
##     arrosées de la Terre (environ 12 m/an en moyenne longue) ;
##   - rivières : jamais une cellule dont l'aval est plus haut qu'elle ;
##   - lacs : une part des terres comparable à celle de la Terre (2 à 4 %) ;
##   - oasis : petits points d'eau en climat aride, jamais un grand lac.

const C := preload("res://tests/plausibility/plausibility_common.gd")
const PHASES: Array[String] = [
	"base_elevation", "crust_age", "cratering", "erosion", "final_climate", "water", "ice_caps", "biomes",
]
const CASES := {
	"earth": {},
	"dry": {"ocean_ratio": 30.0, "global_humidity": 0.2, "avg_temperature": 22.0, "seed": 777},
}
const MAX_RAIN_MM := 13000.0
const MAX_FRESHWATER_SHARE := 0.05
const MAX_OASIS_CELLS := 120
const OASIS_ARIDITY_MARGIN_MM := 150.0


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	for case_name in CASES:
		if not _check_case(case_name, CASES[case_name]):
			C.finish(get_tree(), false)
			return
	C.finish(get_tree(), true)


func _check_case(case_name: String, overrides: Dictionary) -> bool:
	var size := C.DEFAULT_RESOLUTION
	var gpu := PGGPUContext.new(size)
	if gpu == null or gpu.rd == null:
		return false
	var orchestrator := PGGPUOrchestrator.new(gpu, size, C.params(size, overrides))
	if orchestrator.rd == null:
		gpu.cleanup()
		return false
	orchestrator.run_simulation(PHASES)
	var heights := C.channel_r_rgba32f(gpu.readback_texture_raw("geo"))
	var rain := C.channel_r_rgba32f(gpu.readback_texture_raw("climate_physics"))
	var temperature := C.channel_r_rgba32f(gpu.readback_texture_raw("climate"))
	var water := gpu.readback_texture_raw("water_mask")
	var directions := gpu.readback_texture_raw("flow_direction")
	var biome_ids := gpu.readback_texture_raw("biome_id").to_int32_array()
	orchestrator.cleanup()
	gpu.cleanup()

	var land := 0
	var fresh := 0
	var rain_max := 0.0
	var climbing := 0
	var worst_climb := 0.0
	for i in range(water.size()):
		if water[i] == PGHydrologySolver.WATER_SALT:
			continue
		land += 1
		rain_max = maxf(rain_max, rain[i])
		if water[i] == PGHydrologySolver.WATER_FRESH:
			fresh += 1
			continue
		if directions[i] >= 8:
			continue
		var target := _downstream(i, directions[i], size)
		if water[target] == PGHydrologySolver.WATER_NONE and heights[target] > heights[i]:
			climbing += 1
			worst_climb = maxf(worst_climb, heights[target] - heights[i])
	var share := float(fresh) / float(maxi(land, 1))
	C.report("water_cycle.%s.rain_max" % case_name, rain_max <= MAX_RAIN_MM and rain_max > 1000.0,
		snappedf(rain_max, 1.0), "1000 à %d mm/an sur les terres" % int(MAX_RAIN_MM))
	C.report("water_cycle.%s.rivers_descend" % case_name, climbing == 0, climbing,
		"aucune cellule terrestre dont l'aval est plus haut", "au pire %.2f m" % worst_climb)
	C.report("water_cycle.%s.freshwater_share" % case_name,
		share > 0.0 and share <= MAX_FRESHWATER_SHARE, snappedf(share * 100.0, 0.01),
		"> 0 et <= %.0f %% des terres émergées" % (MAX_FRESHWATER_SHARE * 100.0))
	_check_oases(case_name, biome_ids, water, rain, temperature, size)
	return true


## Chaque masse d'eau contenant des cellules « Oasis » doit être petite et
## recevoir moins de pluie que la limite aride de Köppen (BW = moitié de
## 20 T + 280), à la marge près du bruit des écotones.
func _check_oases(case_name: String, biome_ids: PackedInt32Array, water: PackedByteArray,
		rain: PackedFloat32Array, temperature: PackedFloat32Array, size: Vector2i) -> void:
	var biomes: Array = PGPlanetData.get_biomes_for_gpu(PGPlanetData.TYPE_TERRAN)
	var oasis_id := -1
	for index in range(biomes.size()):
		if (biomes[index] as PGBiome).get_nom() == "Oasis":
			oasis_id = index
	var oasis_cells := 0
	var wet := 0
	var largest := 0
	var seen := PackedByteArray()
	seen.resize(water.size())
	for i in range(water.size()):
		if biome_ids[i] != oasis_id:
			continue
		oasis_cells += 1
		var limit := maxf(20.0 * temperature[i] + 280.0, 0.0) * 0.5
		if rain[i] > limit + OASIS_ARIDITY_MARGIN_MM:
			wet += 1
		if seen[i] == 0 and water[i] == PGHydrologySolver.WATER_FRESH:
			largest = maxi(largest, _water_body_cells(i, water, seen, size))
	C.report("water_cycle.%s.oasis_small" % case_name, oasis_id >= 0 and largest <= MAX_OASIS_CELLS,
		largest, "<= %d km² par masse d'eau classée oasis" % MAX_OASIS_CELLS, "%d cellules" % oasis_cells)
	C.report("water_cycle.%s.oasis_arid" % case_name, wet == 0, wet,
		"aucune oasis hors climat désertique")


func _water_body_cells(start: int, water: PackedByteArray, seen: PackedByteArray, size: Vector2i) -> int:
	var queue := PackedInt32Array([start])
	seen[start] = 1
	var head := 0
	while head < queue.size():
		var cell := queue[head]
		head += 1
		for direction in range(8):
			var other := _downstream(cell, direction, size)
			if seen[other] == 0 and water[other] == PGHydrologySolver.WATER_FRESH:
				seen[other] = 1
				queue.append(other)
	return queue.size()


func _downstream(cell: int, direction: int, size: Vector2i) -> int:
	var x := posmod(cell % size.x + PGHydrologySolver.NEIGHBOR_DX[direction], size.x)
	var y := clampi(cell / size.x + PGHydrologySolver.NEIGHBOR_DY[direction], 0, size.y - 1)
	return y * size.x + x
