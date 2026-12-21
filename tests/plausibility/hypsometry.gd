extends Node

## R2 : distribution des altitudes. Sur le template « Mountain World », une
## part non nulle des terres doit dépasser 3000 m. Sur une planète de type
## terrestre à 71 % d'océan, la profondeur médiane de l'océan doit rester dans
## l'ordre de grandeur terrestre (environ -3700 m sur Terre).

const C := preload("res://tests/plausibility/plausibility_common.gd")
const HIGH_LAND_M := 3000.0
const MIN_HIGH_LAND_FRACTION := 0.001
const OCEAN_MEDIAN_RANGE_M := Vector2(-5000.0, -3000.0)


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
	var depths := PackedFloat32Array()
	for value in heights:
		if value < float(earth["sea_level"]):
			depths.append(value - float(earth["sea_level"]))
	depths.sort()
	var median := depths[depths.size() / 2] if depths.size() > 0 else 0.0
	C.report(
		"hypsometry.earth_ocean_median_depth",
		median >= OCEAN_MEDIAN_RANGE_M.x and median <= OCEAN_MEDIAN_RANGE_M.y,
		snappedf(median, 1.0),
		"entre %d et %d m" % [int(OCEAN_MEDIAN_RANGE_M.x), int(OCEAN_MEDIAN_RANGE_M.y)]
	)
	C.finish(get_tree(), true)
