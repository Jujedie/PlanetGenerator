extends Node

## A1 : le pourcentage d'océan obtenu doit suivre le pourcentage demandé à
## ±1 point, bornes 0 et 100 % comprises, à deux résolutions (cellule de
## 1 km² : le rayon suit la résolution) et pour les templates extrêmes. La
## grille est équivalente (contrat de Lambert), donc la part des cellules sous
## le niveau de la mer est directement une part de surface.
##
## Lot L9 : le ratio exact ne doit plus s'obtenir en remontant les fonds
## marins (décalage vertical uniforme de L1). Pour chaque ratio strictement
## entre 0 et 100 %, la profondeur médiane de l'océan reste sous -3000 m et
## moins de 10 % de l'océan a moins de 200 m de fond.

const C := preload("res://tests/plausibility/plausibility_common.gd")
const REQUESTED := [0.0, 10.0, 24.0, 30.0, 55.0, 71.0, 90.0, 100.0]
const SECOND_RESOLUTION := Vector2i(512, 256)
const TEMPLATES := ["Dry World", "Ocean World"]
const TOLERANCE_POINTS := 1.0
const MAX_OCEAN_MEDIAN_M := -3000.0
const SHALLOW_OCEAN_M := 200.0
const MAX_SHALLOW_OCEAN_FRACTION := 0.10


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	for requested in REQUESTED:
		if not _check("ocean_ratio.%d" % int(requested), C.params(C.DEFAULT_RESOLUTION, {"ocean_ratio": requested})):
			return
	for requested in REQUESTED:
		var p := C.params(SECOND_RESOLUTION, {
			"ocean_ratio": requested,
			"planet_radius": _radius_for_1km2_cells(SECOND_RESOLUTION),
		})
		if not _check("ocean_ratio.%dx%d.%d" % [SECOND_RESOLUTION.x, SECOND_RESOLUTION.y, int(requested)], p):
			return
	for template_name in TEMPLATES:
		var p := C.params(C.DEFAULT_RESOLUTION, PGPlanetTemplates.values(template_name))
		if not _check("ocean_ratio.template.%s" % str(template_name).to_snake_case(), p):
			return
	C.finish(get_tree(), true)


func _check(id: String, p: Dictionary) -> bool:
	var requested := float(p["ocean_ratio"])
	var layers := C.run_full(p)
	if not layers.has("geo"):
		C.finish(get_tree(), false)
		return false
	var heights := C.channel_r_rgba32f(layers["geo"])
	var sea_level := float(p["sea_level"])
	var below := 0
	var shallow := 0
	var depths := PackedFloat32Array()
	for value in heights:
		if value < sea_level:
			below += 1
			depths.append(value - sea_level)
			if sea_level - value < SHALLOW_OCEAN_M:
				shallow += 1
	var obtained := 100.0 * float(below) / float(maxi(heights.size(), 1))
	C.report(
		id,
		absf(obtained - requested) <= TOLERANCE_POINTS,
		snappedf(obtained, 0.01),
		"%.1f ± %.1f %%" % [requested, TOLERANCE_POINTS],
		"part des cellules sous le niveau de la mer"
	)
	if requested > 0.0 and requested < 100.0 and depths.size() > 0:
		depths.sort()
		var median := depths[depths.size() / 2]
		var shallow_fraction := float(shallow) / float(depths.size())
		C.report(
			id + ".depth",
			median <= MAX_OCEAN_MEDIAN_M and shallow_fraction < MAX_SHALLOW_OCEAN_FRACTION,
			snappedf(median, 1.0),
			"médiane <= %d m et < %d %% de l'océan à moins de %d m" % [
				int(MAX_OCEAN_MEDIAN_M), roundi(MAX_SHALLOW_OCEAN_FRACTION * 100.0), int(SHALLOW_OCEAN_M)],
			"%.2f %% de l'océan à moins de %d m" % [shallow_fraction * 100.0, int(SHALLOW_OCEAN_M)]
		)
	return true


## Surface 4πR² = w × h km² : une cellule de la grille équivalente vaut 1 km².
static func _radius_for_1km2_cells(resolution: Vector2i) -> float:
	return sqrt(float(resolution.x * resolution.y) / (4.0 * PI))
