extends Node

## R2 : distribution des altitudes (lot L9, tectonique et relief).
##
## - Mountain World : une part non nulle des terres dépasse 3000 m.
## - Planète de type terrestre à 71 % d'océan (752×376, rayon 150 km) :
##   entre 1 et 5 % des terres au-dessus de 3000 m, profondeur médiane de
##   l'océan entre -4500 et -3500 m (environ -3700 à -4000 m sur Terre), moins
##   de 10 % de l'océan à moins de 200 m de fond (environ 8 % sur Terre).
## - Chaîne de montagnes : à 1000 km de rayon (16 % de la circonférence,
##   proportion des Andes sur Terre), au moins une chaîne continue de plus de
##   1000 km au-dessus de 1500 m. Mesurée sur les seules phases topographiques.

const C := preload("res://tests/plausibility/plausibility_common.gd")
const HIGH_LAND_M := 3000.0
const MIN_HIGH_LAND_FRACTION := 0.001
const EARTH_HIGH_LAND_RANGE := Vector2(0.01, 0.05)
const OCEAN_MEDIAN_RANGE_M := Vector2(-4500.0, -3500.0)
const SHALLOW_OCEAN_M := 200.0
const MAX_SHALLOW_OCEAN_FRACTION := 0.10
const CHAIN_RADIUS_KM := 1000.0
const CHAIN_MIN_HEIGHT_M := 1500.0
const CHAIN_MIN_LENGTH_KM := 1000.0


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	var mountain := PGPlanetTemplates.values("Mountain World")
	var p := C.params(C.DEFAULT_RESOLUTION, mountain)
	var layers := C.run_full(p)
	if not layers.has("geo"):
		C.finish(get_tree(), false)
		return
	var heights := C.channel_r_rgba32f(layers["geo"])
	var sea_level := float(p["sea_level"])
	var land := 0
	var high := 0
	var max_height := -INF
	for value in heights:
		if value >= sea_level:
			land += 1
			max_height = maxf(max_height, value)
			if value - sea_level >= HIGH_LAND_M:
				high += 1
	var high_fraction := float(high) / float(maxi(land, 1))
	C.report(
		"hypsometry.mountain_world_high_land",
		high_fraction >= MIN_HIGH_LAND_FRACTION,
		snappedf(high_fraction * 100.0, 0.001),
		">= %.1f %% des terres au-dessus de %d m" % [MIN_HIGH_LAND_FRACTION * 100.0, int(HIGH_LAND_M)],
		"altitude maximale %.0f m" % max_height
	)

	var earth := C.params(C.DEFAULT_RESOLUTION, {"ocean_ratio": 71.0})
	layers = C.run_full(earth)
	if not layers.has("geo"):
		C.finish(get_tree(), false)
		return
	heights = C.channel_r_rgba32f(layers["geo"])
	sea_level = float(earth["sea_level"])
	var depths := PackedFloat32Array()
	land = 0
	high = 0
	var shallow := 0
	for value in heights:
		if value < sea_level:
			depths.append(value - sea_level)
			if sea_level - value < SHALLOW_OCEAN_M:
				shallow += 1
		else:
			land += 1
			if value - sea_level >= HIGH_LAND_M:
				high += 1
	depths.sort()
	var median := depths[depths.size() / 2] if depths.size() > 0 else 0.0
	C.report(
		"hypsometry.earth_ocean_median_depth",
		median >= OCEAN_MEDIAN_RANGE_M.x and median <= OCEAN_MEDIAN_RANGE_M.y,
		snappedf(median, 1.0),
		"entre %d et %d m" % [int(OCEAN_MEDIAN_RANGE_M.x), int(OCEAN_MEDIAN_RANGE_M.y)]
	)
	var shallow_fraction := float(shallow) / float(maxi(depths.size(), 1))
	C.report(
		"hypsometry.earth_shallow_ocean",
		shallow_fraction < MAX_SHALLOW_OCEAN_FRACTION,
		snappedf(shallow_fraction * 100.0, 0.01),
		"< %d %% de l'océan à moins de %d m de fond" % [roundi(MAX_SHALLOW_OCEAN_FRACTION * 100.0), int(SHALLOW_OCEAN_M)]
	)
	high_fraction = float(high) / float(maxi(land, 1))
	C.report(
		"hypsometry.earth_high_land",
		high_fraction >= EARTH_HIGH_LAND_RANGE.x and high_fraction <= EARTH_HIGH_LAND_RANGE.y,
		snappedf(high_fraction * 100.0, 0.01),
		"entre %d et %d %% des terres au-dessus de %d m" % [
			roundi(EARTH_HIGH_LAND_RANGE.x * 100.0), roundi(EARTH_HIGH_LAND_RANGE.y * 100.0), int(HIGH_LAND_M)]
	)

	var chain_km := _longest_chain_km()
	if chain_km < 0.0:
		C.finish(get_tree(), false)
		return
	C.report(
		"hypsometry.earth_mountain_chain",
		chain_km >= CHAIN_MIN_LENGTH_KM,
		snappedf(chain_km, 1.0),
		">= %d km continus au-dessus de %d m (rayon %d km)" % [
			int(CHAIN_MIN_LENGTH_KM), int(CHAIN_MIN_HEIGHT_M), int(CHAIN_RADIUS_KM)],
		"plus long chemin dans une zone connexe, en cellules de 1 km"
	)
	C.finish(get_tree(), true)


## Longueur (km) de la plus longue chaîne continue au-dessus de
## CHAIN_MIN_HEIGHT_M : diamètre approché (double parcours en largeur,
## 8-connexité, raccord 0°/360°) de chaque zone connexe. Un pas compte 1 km,
## ce qui sous-estime les pas diagonaux. Renvoie -1 si le GPU manque.
func _longest_chain_km() -> float:
	var resolution := PGPlanetGridContract.logical_dimensions(CHAIN_RADIUS_KM)
	var p := C.params(resolution, {"ocean_ratio": 71.0, "planet_radius": CHAIN_RADIUS_KM})
	var w := resolution.x
	var h := resolution.y
	var gpu := PGGPUContext.new(resolution)
	if gpu == null or gpu.rd == null:
		return -1.0
	var orchestrator := PGGPUOrchestrator.new(gpu, resolution, p)
	if orchestrator == null or orchestrator.rd == null:
		gpu.cleanup()
		return -1.0
	orchestrator.run_base_elevation_phase(p, w, h)
	orchestrator.run_crust_age_phase(p, w, h)
	orchestrator.run_cratering_phase(p, w, h)
	gpu.sync_for_cpu("plausibility_chain")
	var heights := C.channel_r_rgba32f(gpu.readback_texture_raw("geo"))
	orchestrator.cleanup()
	gpu.cleanup()

	var threshold := float(p["sea_level"]) + CHAIN_MIN_HEIGHT_M
	# -1 : hors chaîne ; -2 : dans la chaîne, non visité ; >= 0 : marque de visite.
	var state := PackedInt32Array()
	state.resize(w * h)
	state.fill(-1)
	var cells := PackedInt32Array()
	for i in heights.size():
		if heights[i] >= threshold:
			state[i] = -2
			cells.append(i)
	var best := 0
	var component := 0
	for start in cells:
		if state[start] != -2:
			continue
		# Premier parcours : marque la zone et trouve son point le plus éloigné.
		var far := _bfs(state, w, h, start, -2, component * 2)
		var second := _bfs(state, w, h, far.x, component * 2, component * 2 + 1)
		best = maxi(best, second.y)
		component += 1
	return float(best)


## Parcours en largeur depuis `start` sur les cellules dont l'état vaut
## `from_mark` ; les marque `to_mark`. Renvoie (cellule la plus éloignée, distance).
func _bfs(state: PackedInt32Array, w: int, h: int, start: int, from_mark: int, to_mark: int) -> Vector2i:
	var queue := PackedInt32Array([start])
	var dist := {start: 0}
	state[start] = to_mark
	var head := 0
	var far := Vector2i(start, 0)
	while head < queue.size():
		var cell := queue[head]
		head += 1
		var d: int = dist[cell]
		if d > far.y:
			far = Vector2i(cell, d)
		var x := cell % w
		var y := cell / w
		for dy in [-1, 0, 1]:
			var ny: int = y + dy
			if ny < 0 or ny >= h:
				continue
			for dx in [-1, 0, 1]:
				if dx == 0 and dy == 0:
					continue
				var n: int = ny * w + posmod(x + dx, w)
				if state[n] == from_mark:
					state[n] = to_mark
					dist[n] = d + 1
					queue.append(n)
	return far
