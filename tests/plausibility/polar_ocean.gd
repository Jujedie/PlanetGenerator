extends Node

## A3 : toute cellule sous le niveau de la mer reliée à l'océan reste de l'eau,
## quelle que soit sa température. La température choisit seulement entre eau
## libre et glace de mer ; elle ne transforme jamais un fond marin en terre.
##
## Une petite part de dépressions continentales sèches (type mer Morte) reste
## physiquement possible : la tolérance est de 1 % des cellules sous la mer.

const C := preload("res://tests/plausibility/plausibility_common.gd")
const MAX_DRY_FRACTION := 0.01
const POLAR_LATITUDE_DEG := 60.0


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	var resolution := C.DEFAULT_RESOLUTION
	var p := C.params(resolution, {"ocean_ratio": 71.0, "avg_temperature": 15.0})
	var layers := C.run_full(p)
	if not layers.has("geo") or not layers.has("water_mask"):
		C.finish(get_tree(), false)
		return
	var heights := C.channel_r_rgba32f(layers["geo"])
	var water: PackedByteArray = layers["water_mask"]
	var sea_level := float(p["sea_level"])
	var below := 0
	var below_dry := 0
	var polar_below := 0
	var polar_below_dry := 0
	for y in range(resolution.y):
		var polar := absf(C.contract_latitude_deg(y, resolution)) >= POLAR_LATITUDE_DEG
		for x in range(resolution.x):
			var i := y * resolution.x + x
			if heights[i] >= sea_level:
				continue
			var dry := water[i] == PGHydrologySolver.WATER_NONE
			below += 1
			if dry:
				below_dry += 1
			if polar:
				polar_below += 1
				if dry:
					polar_below_dry += 1
	var dry_fraction := float(below_dry) / float(maxi(below, 1))
	var polar_dry_fraction := float(polar_below_dry) / float(maxi(polar_below, 1))
	C.report(
		"polar_ocean.below_sea_level_is_water",
		dry_fraction <= MAX_DRY_FRACTION,
		snappedf(dry_fraction * 100.0, 0.01),
		"<= %.1f %% des cellules sous la mer classées terre" % (MAX_DRY_FRACTION * 100.0),
		"global ; au-delà de %d° : %.2f %% (%d / %d)" % [
			int(POLAR_LATITUDE_DEG), polar_dry_fraction * 100.0, polar_below_dry, polar_below
		]
	)
	C.finish(get_tree(), true)
