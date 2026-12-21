extends Node

## A2 / R3 : la température doit dépendre de la latitude réelle définie par le
## contrat de grille (projection cylindrique équivalente de Lambert).
##
## Planète de type terrestre, 71 % d'océan, température moyenne 15 °C.
## Contrôles :
##  - température moyenne par bande de 15° décroissante de l'équateur aux pôles ;
##  - moyenne globale (grille équivalente, donc moyenne simple) égale au
##    paramètre `avg_temperature` à ±2 °C ;
##  - profil zonal proche du climat terrestre actuel (moyennes annuelles
##    approximatives de l'air en surface, deux hémisphères confondus).

const C := preload("res://tests/plausibility/plausibility_common.gd")
const BAND_DEG := 15.0
## Bandes 0-15°, 15-30°, ... 75-90°.
const EARTH_ZONAL_MEAN_C := [26.0, 22.0, 14.0, 5.0, -6.0, -22.0]
const EARTH_TOLERANCE_C := [5.0, 5.0, 5.0, 6.0, 7.0, 10.0]
const GLOBAL_MEAN_TOLERANCE_C := 2.0
const MONOTONIC_SLACK_C := 0.5


func _ready() -> void:
	call_deferred("_run")


func _run() -> void:
	var resolution := C.DEFAULT_RESOLUTION
	var p := C.params(resolution, {"ocean_ratio": 71.0, "avg_temperature": 15.0})
	var fields := C.run_until_climate(p)
	if not fields.has("climate"):
		C.finish(get_tree(), false)
		return
	var temperature := C.channel_r_rgba32f(fields["climate"])
	var band_count := int(90.0 / BAND_DEG)
	var sums := PackedFloat64Array()
	var counts := PackedInt64Array()
	sums.resize(band_count)
	counts.resize(band_count)
	var total := 0.0
	for y in range(resolution.y):
		var lat := absf(C.contract_latitude_deg(y, resolution))
		var band := mini(int(lat / BAND_DEG), band_count - 1)
		for x in range(resolution.x):
			var t := temperature[y * resolution.x + x]
			sums[band] += t
			counts[band] += 1
			total += t
	var means: Array[float] = []
	for b in range(band_count):
		means.append(snappedf(sums[b] / float(maxi(counts[b], 1)), 0.01))

	var monotonic := true
	for b in range(1, band_count):
		if means[b] > means[b - 1] + MONOTONIC_SLACK_C:
			monotonic = false
	C.report("temperature.decreases_toward_poles", monotonic, means, "décroissante par bande de 15°")

	var global_mean := total / float(maxi(temperature.size(), 1))
	var target := float(p["avg_temperature"])
	C.report(
		"temperature.global_mean_matches_parameter",
		absf(global_mean - target) <= GLOBAL_MEAN_TOLERANCE_C,
		snappedf(global_mean, 0.01),
		"%.1f ± %.1f °C" % [target, GLOBAL_MEAN_TOLERANCE_C]
	)

	var worst := 0.0
	var earth_ok := true
	for b in range(band_count):
		var delta := means[b] - float(EARTH_ZONAL_MEAN_C[b])
		if absf(delta) > float(EARTH_TOLERANCE_C[b]):
			earth_ok = false
		if absf(delta) > absf(worst):
			worst = delta
	C.report(
		"temperature.earth_zonal_profile",
		earth_ok,
		means,
		EARTH_ZONAL_MEAN_C,
		"écart maximal %.1f °C ; tolérances %s" % [worst, str(EARTH_TOLERANCE_C)]
	)
	C.finish(get_tree(), true)
