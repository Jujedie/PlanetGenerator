extends Node

## A1 : le pourcentage d'océan obtenu doit suivre le pourcentage demandé à
## ±1 point. La grille est équivalente (contrat de Lambert), donc la part des
## cellules sous le niveau de la mer est directement une part de surface.

const C := preload("res://tests/plausibility/plausibility_common.gd")
const REQUESTED := [10.0, 30.0, 55.0, 71.0, 90.0]
const TOLERANCE_POINTS := 1.0


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	for requested in REQUESTED:
		var p := C.params(C.DEFAULT_RESOLUTION, {"ocean_ratio": requested})
		var layers := C.run_full(p)
		if not layers.has("geo"):
			C.finish(get_tree(), false)
			return
		var heights := C.channel_r_rgba32f(layers["geo"])
		var sea_level := float(p["sea_level"])
		var below := 0
		for value in heights:
			if value < sea_level:
				below += 1
		var obtained := 100.0 * float(below) / float(maxi(heights.size(), 1))
		C.report(
			"ocean_ratio.%d" % int(requested),
			absf(obtained - requested) <= TOLERANCE_POINTS,
			snappedf(obtained, 0.01),
			"%.1f ± %.1f %%" % [requested, TOLERANCE_POINTS],
			"part des cellules sous le niveau de la mer"
		)
	C.finish(get_tree(), true)
