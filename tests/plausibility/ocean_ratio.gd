extends Node

## A1 : le pourcentage d'océan obtenu doit suivre le pourcentage demandé à
## ±1 point, bornes 0 et 100 % comprises, à deux résolutions (cellule de
## 1 km² : le rayon suit la résolution) et pour les templates extrêmes. La
## grille est équivalente (contrat de Lambert), donc la part des cellules sous
## le niveau de la mer est directement une part de surface.

const C := preload("res://tests/plausibility/plausibility_common.gd")
const REQUESTED := [0.0, 10.0, 24.0, 30.0, 55.0, 71.0, 90.0, 100.0]
const SECOND_RESOLUTION := Vector2i(512, 256)
const TEMPLATES := ["Dry World", "Ocean World"]
const TOLERANCE_POINTS := 1.0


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
	for value in heights:
		if value < sea_level:
			below += 1
	var obtained := 100.0 * float(below) / float(maxi(heights.size(), 1))
	C.report(
		id,
		absf(obtained - requested) <= TOLERANCE_POINTS,
		snappedf(obtained, 0.01),
		"%.1f ± %.1f %%" % [requested, TOLERANCE_POINTS],
		"part des cellules sous le niveau de la mer"
	)
	return true


## Surface 4πR² = w × h km² : une cellule de la grille équivalente vaut 1 km².
static func _radius_for_1km2_cells(resolution: Vector2i) -> float:
	return sqrt(float(resolution.x * resolution.y) / (4.0 * PI))
